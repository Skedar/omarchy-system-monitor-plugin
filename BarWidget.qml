pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.skedar.simple-system-monitor"

  property bool popupOpen: false
  property int cpuUsage: 0
  property int cpuTemperature: 0
  property int memoryUsage: 0
  property real memoryUsedBytes: 0
  property real memoryTotalBytes: 0
  property int diskUsage: 0
  property real diskUsedBytes: 0
  property real diskTotalBytes: 0

  // Parsed live lists of GPUs and active network links.
  // Each GPU entry: { id, vendor, name, primary, powered, inUse, usage, temperature }
  property var gpus: []
  // Each NET entry: { dev, kind, label, downloadRate, uploadRate, usage, speedMbps, downloadActive }
  property var netLinks: []

  // Delta baselines for smooth real-interval CPU, Intel GPU (RC6), and NET rates.
  property bool hasBaseline: false
  property real prevTimestampMs: 0
  property real prevCpuTotal: 0
  property real prevCpuIdle: 0
  property var prevGpuRc6: ({})
  property var prevGpuUsage: ({})
  property var gpuIdleStreak: ({})
  property var prevNetCounters: ({})
  property var netSustainedSamples: ({})

  // Streaming & supervision limits for the stats collector process.
  readonly property int maxStatsLines: 64
  readonly property int maxStatsBytes: 8192
  readonly property int maxLineBytes: 512
  readonly property int processDeadlineMs: 2500
  property var pendingStatsLines: []
  property int pendingStatsBytes: 0
  property bool statsStreamFailed: false
  property bool statsTimedOut: false

  readonly property bool opened: popupOpen
  readonly property color contentForeground: Commons.Color.popups.text
  readonly property string contentFontFamily: root.bar ? root.bar.fontFamily : Style.font.family
  readonly property string runnerPath: decodeURIComponent(Qt.resolvedUrl("run-bounded.py").toString().replace(/^file:\/\//, ""))
  readonly property string collectorPath: decodeURIComponent(Qt.resolvedUrl("collect-stats.py").toString().replace(/^file:\/\//, ""))
  readonly property real baseLabelColWidth: strings.t("label.disk").length > 5 ? Style.space(58) : Style.space(52)

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // Display mode for GPUs:
  // - 0 GPUs: hidden
  // - 1 GPU: single row for that GPU
  // - 2+ GPUs with >= 2 in use: split into separate rows (primary on top, secondary below)
  // - 2+ GPUs with 0 or 1 in use: unified single row showing the active GPU's bar,
  //   with "gpu1 | gpu2" subtitle highlighting the active GPU in accent color.
  readonly property var activeGpus: {
    const out = []
    for (let i = 0; i < gpus.length; i += 1) {
      if (gpus[i] && gpus[i].inUse) out.push(gpus[i])
    }
    return out
  }
  readonly property bool splitGpus: gpus.length > 1 && activeGpus.length > 1
  readonly property var unifiedGpu: activeGpus.length > 0 ? activeGpus[0] : (gpus.length > 0 ? gpus[0] : null)

  implicitWidth: root.vertical ? root.barSize : button.implicitWidth
  implicitHeight: root.vertical ? button.implicitHeight : root.barSize

  function clamp(value, minimum, maximum) {
    return Math.max(minimum, Math.min(maximum, value))
  }

  function parseInteger(value, fallback) {
    const parsed = Number(value)
    return isNaN(parsed) ? fallback : Math.round(parsed)
  }

  function parseNumber(value, fallback) {
    const parsed = Number(value)
    return isNaN(parsed) ? fallback : parsed
  }

  function formatScaled(numeric, wholeThreshold) {
    const units = ["B", "K", "M", "G", "T", "P"]
    let value = Math.max(0, Number(numeric) || 0)
    let index = 0
    while (value >= 1024 && index < units.length - 1) {
      value /= 1024
      index += 1
    }

    const useWhole = value >= wholeThreshold || index === 0 || (Math.round(value * 10) % 10 === 0)
    const formatted = useWhole
      ? Commons.I18n.formatNumber(Math.round(value), 0)
      : Commons.I18n.formatNumber(value, 1)
    return formatted + units[index]
  }

  function formatBytes(bytes) {
    return formatScaled(bytes, 100)
  }

  function formatRate(bytesPerSecond) {
    return formatScaled(bytesPerSecond, 10) + "/s"
  }

  function formatPercent(value) {
    return Commons.I18n.formatNumber(clamp(Math.round(Number(value) || 0), 0, 100), 0) + "%"
  }

  function formatTemp(value) {
    const numeric = Math.round(Number(value) || 0)
    return numeric > 0 ? Commons.I18n.formatNumber(numeric, 0) + "°C" : "—"
  }

  function refresh() {
    if (statsProcess.running) return
    pendingStatsLines = []
    pendingStatsBytes = 0
    statsStreamFailed = false
    statsTimedOut = false
    statsProcess.running = true
    processDeadlineTimer.restart()
  }

  function resetBaselines() {
    hasBaseline = false
    prevTimestampMs = 0
    prevCpuTotal = 0
    prevCpuIdle = 0
    prevGpuRc6 = ({})
    prevGpuUsage = ({})
    gpuIdleStreak = ({})
    prevNetCounters = ({})
    netSustainedSamples = ({})
  }

  function terminateCollector() {
    processDeadlineTimer.stop()
    pendingStatsLines = []
    pendingStatsBytes = 0
    if (statsProcess.running) {
      statsProcess.signal(15)
      statsProcess.running = false
      processKillTimer.restart()
    }
  }

  function stopCollector() {
    processDeadlineTimer.stop()
    processKillTimer.stop()
    pendingStatsLines = []
    pendingStatsBytes = 0
    if (statsProcess.running) {
      statsProcess.signal(15)
      statsProcess.running = false
    }
  }

  function open() {
    if (!popupOpen) {
      popupOpen = true
      refresh()
    }
  }

  function close() {
    popupOpen = false
    primerTimer.stop()
    stopCollector()
    resetBaselines()
  }

  Component.onDestruction: {
    primerTimer.stop()
    pollTimer.stop()
    closeTimer.stop()
    stopCollector()
  }

  function toggle() {
    if (popupOpen) close()
    else open()
  }

  function closeForPopoutSwitch() {
    close()
  }

  function launchBtop() {
    close()
    if (root.bar) root.bar.run("omarchy-launch-or-focus-tui btop")
  }

  function parseStats(inputLines) {
    const lines = Array.isArray(inputLines)
      ? inputLines
      : String(inputLines || "").slice(0, maxStatsBytes).trim().split("\n")

    let sampleTs = 0
    let hasCpu = false
    let sampleCpuTotal = -1
    let sampleCpuIdle = -1
    let sampleCpuTemp = -1
    let hasMem = false
    let sampleMemUsage = 0
    let sampleMemUsed = 0
    let sampleMemTotal = 0
    let hasDisk = false
    let sampleDiskUsage = 0
    let sampleDiskUsed = 0
    let sampleDiskTotal = 0
    const rawGpus = []
    const rawNets = []

    for (let i = 0; i < lines.length && i < maxStatsLines; i += 1) {
      const fields = String(lines[i] || "").split("|")
      if (fields.length < 2) continue

      if (fields[0] === "TS" && fields.length >= 2) {
        sampleTs = parseNumber(fields[1], 0)
      } else if (fields[0] === "CPU" && fields.length >= 4) {
        hasCpu = true
        sampleCpuTotal = parseNumber(fields[1], -1)
        sampleCpuIdle = parseNumber(fields[2], -1)
        sampleCpuTemp = Math.max(parseInteger(fields[3], 0), 0)
      } else if (fields[0] === "MEM" && fields.length >= 4) {
        hasMem = true
        sampleMemUsage = clamp(parseInteger(fields[1], 0), 0, 100)
        sampleMemUsed = Math.max(parseNumber(fields[2], 0), 0)
        sampleMemTotal = Math.max(parseNumber(fields[3], 0), 0)
      } else if (fields[0] === "DISK" && fields.length >= 4) {
        hasDisk = true
        sampleDiskUsage = clamp(parseInteger(fields[1], 0), 0, 100)
        sampleDiskUsed = Math.max(parseNumber(fields[2], 0), 0)
        sampleDiskTotal = Math.max(parseNumber(fields[3], 0), 0)
      } else if (fields[0] === "GPU" && fields.length >= 10) {
        rawGpus.push({
          id: fields[1].trim().slice(0, 24),
          vendor: fields[2].trim().slice(0, 16),
          name: fields[3].trim().slice(0, 64),
          primary: fields[4] === "1",
          powered: fields[5] === "1",
          hasApp: fields[6] === "1",
          usage: clamp(parseInteger(fields[7], -1), -1, 100),
          temperature: Math.max(parseInteger(fields[8], 0), 0),
          rc6Ms: parseNumber(fields[9], -1)
        })
      } else if (fields[0] === "NET" && fields.length >= 7) {
        rawNets.push({
          dev: fields[1].trim().slice(0, 32),
          kind: fields[2].trim().slice(0, 16),
          label: fields[3].trim().slice(0, 16),
          rxBytes: Math.max(parseNumber(fields[4], 0), 0),
          txBytes: Math.max(parseNumber(fields[5], 0), 0),
          speedMbps: Math.max(parseInteger(fields[6], 0), 0)
        })
      }
    }

    // Reject incomplete or corrupt frames and retain the last valid stats.
    if (sampleTs <= 0 || !hasCpu || !hasMem) return

    memoryUsage = sampleMemUsage
    memoryUsedBytes = sampleMemUsed
    memoryTotalBytes = sampleMemTotal

    if (hasDisk) {
      diskUsage = sampleDiskUsage
      diskUsedBytes = sampleDiskUsed
      diskTotalBytes = sampleDiskTotal
    }

    const deltaMs = hasBaseline && sampleTs > prevTimestampMs
      ? (sampleTs - prevTimestampMs)
      : 0

    // CPU
    if (sampleCpuTemp >= 0) cpuTemperature = sampleCpuTemp
    if (sampleCpuTotal >= 0 && sampleCpuIdle >= 0) {
      if (hasBaseline && sampleCpuTotal > prevCpuTotal) {
        const dTotal = sampleCpuTotal - prevCpuTotal
        const dIdle = Math.max(0, sampleCpuIdle - prevCpuIdle)
        cpuUsage = clamp(Math.round(100 * (dTotal - dIdle) / dTotal), 0, 100)
      }
      prevCpuTotal = sampleCpuTotal
      prevCpuIdle = sampleCpuIdle
    }

    // GPUs
    const nextRc6 = {}
    const nextGpuUsage = {}
    const nextIdleStreak = {}
    const parsedGpus = []

    for (let i = 0; i < rawGpus.length; i += 1) {
      const g = rawGpus[i]
      let usage = g.usage

      // Compute Intel GPU busy % from cumulative RC6 sleep residency delta
      if (g.rc6Ms >= 0) {
        nextRc6[g.id] = g.rc6Ms
        const prevRc6 = prevGpuRc6[g.id]
        if (deltaMs >= 50 && prevRc6 !== undefined && g.rc6Ms >= prevRc6) {
          const deltaRc6 = g.rc6Ms - prevRc6
          usage = clamp(Math.round(100 - (deltaRc6 * 100 / deltaMs)), 0, 100)
        } else if (prevGpuUsage[g.id] !== undefined) {
          usage = prevGpuUsage[g.id]
        }
      }
      if (usage >= 0) nextGpuUsage[g.id] = usage

      // Determine active / in-use state with brief idle hysteresis for secondary GPUs
      const activeNow = g.powered && (g.primary || g.hasApp || usage > 0)
      let inUse = activeNow
      if (!g.primary && g.powered) {
        const prevStreak = gpuIdleStreak[g.id] !== undefined ? gpuIdleStreak[g.id] : 99
        if (activeNow) {
          nextIdleStreak[g.id] = 0
          inUse = true
        } else {
          const streak = prevStreak + 1
          nextIdleStreak[g.id] = streak
          inUse = streak < 2
        }
      } else {
        nextIdleStreak[g.id] = activeNow ? 0 : 99
      }

      parsedGpus.push({
        id: g.id,
        vendor: g.vendor,
        name: g.name,
        primary: g.primary,
        powered: g.powered,
        inUse: inUse,
        usage: usage,
        temperature: g.temperature
      })
    }

    prevGpuRc6 = nextRc6
    prevGpuUsage = nextGpuUsage
    gpuIdleStreak = nextIdleStreak
    gpus = parsedGpus

    // Active Network Links
    const nextNetCounters = {}
    const nextSustained = {}
    const parsedNets = []

    for (let i = 0; i < rawNets.length; i += 1) {
      const n = rawNets[i]
      nextNetCounters[n.dev] = { rx: n.rxBytes, tx: n.txBytes }

      let downRate = 0
      let upRate = 0
      const prev = prevNetCounters[n.dev]
      if (deltaMs >= 50 && prev !== undefined) {
        downRate = Math.max(0, (n.rxBytes - prev.rx) * 1000 / deltaMs)
        upRate = Math.max(0, (n.txBytes - prev.tx) * 1000 / deltaMs)
      }

      const usage = n.speedMbps > 0
        ? clamp(Math.round(100 * downRate / (n.speedMbps * 125000)), 0, 100)
        : 0

      const prevSamples = netSustainedSamples[n.dev] || 0
      const samples = downRate >= 524288 ? prevSamples + 1 : 0
      nextSustained[n.dev] = samples

      parsedNets.push({
        dev: n.dev,
        kind: n.kind,
        label: n.label,
        downloadRate: downRate,
        uploadRate: upRate,
        usage: usage,
        speedMbps: n.speedMbps,
        downloadActive: samples >= 2
      })
    }

    prevNetCounters = nextNetCounters
    netSustainedSamples = nextSustained
    netLinks = parsedNets

    const wasBaseline = hasBaseline
    if (sampleTs > 0) {
      prevTimestampMs = sampleTs
      hasBaseline = true
    }

    // Trigger one quick follow-up sample right after opening so CPU/NET/Intel GPU
    // deltas populate in ~250ms instead of waiting a full second.
    if (!wasBaseline && hasBaseline && root.popupOpen) {
      primerTimer.restart()
    }
  }

  // Outer safety watchdog slightly above run-bounded.py's internal deadline.
  readonly property int outerDeadlineMs: processDeadlineMs + 1000

  Process {
    id: statsProcess
    // run-bounded.py caps stdout bytes and enforces the deadline in its own
    // process group BEFORE any bytes reach SplitParser, preventing unbounded
    // line buffering in shell memory even if a probe emits newline-free output.
    command: [
      "python3",
      "-B",
      root.runnerPath,
      String(root.maxStatsBytes),
      String(root.processDeadlineMs),
      "python3",
      "-B",
      root.collectorPath
    ]
    environment: ({ LC_ALL: "C" })
    stdout: SplitParser {
      onRead: function(line) {
        if (root.statsStreamFailed || root.statsTimedOut) return
        const text = String(line || "")
        if (text.length > root.maxLineBytes
            || root.pendingStatsLines.length >= root.maxStatsLines
            || root.pendingStatsBytes + text.length > root.maxStatsBytes) {
          root.statsStreamFailed = true
          root.terminateCollector()
          return
        }
        root.pendingStatsLines.push(text)
        root.pendingStatsBytes += text.length
      }
    }
    onExited: function(exitCode) {
      processDeadlineTimer.stop()
      processKillTimer.stop()
      const lines = root.pendingStatsLines
      const ok = exitCode === 0
        && !root.statsStreamFailed
        && !root.statsTimedOut
        && lines.length > 0
      root.pendingStatsLines = []
      root.pendingStatsBytes = 0
      if (ok) root.parseStats(lines)
    }
  }

  Timer {
    id: processDeadlineTimer
    interval: root.outerDeadlineMs
    repeat: false
    onTriggered: {
      if (!statsProcess.running) return
      root.statsTimedOut = true
      root.terminateCollector()
    }
  }

  Timer {
    id: processKillTimer
    interval: 500
    repeat: false
    onTriggered: {
      if (!statsProcess.running) return
      statsProcess.signal(9)
      statsProcess.running = false
    }
  }

  Timer {
    id: primerTimer
    interval: 250
    repeat: false
    onTriggered: if (root.popupOpen) root.refresh()
  }

  Timer {
    id: pollTimer
    interval: 1000
    repeat: true
    running: root.popupOpen
    onTriggered: root.refresh()
  }

  Timer {
    id: closeTimer
    interval: 250
    repeat: false
    onTriggered: {
      if (!button.tooltipHovered && !popup.containsMouse) root.close()
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰍛"
    tooltipText: strings.t("tooltip")

    onTooltipHoveredChanged: {
      if (tooltipHovered) {
        closeTimer.stop()
        root.open()
      } else {
        closeTimer.restart()
      }
    }

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.LeftButton) root.launchBtop()
    }
  }

  PopupCard {
    id: popup
    anchorItem: button
    bar: root.bar
    owner: root
    triggerMode: "hover"
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(320))
    contentHeight: popup.fittedContentHeight(cardContent.implicitHeight)

    onContainsMouseChanged: {
      if (containsMouse) closeTimer.stop()
      else if (!button.tooltipHovered) closeTimer.restart()
    }

    Item {
      id: cardContent
      width: parent.width
      implicitHeight: content.implicitHeight

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        cursorShape: Qt.PointingHandCursor
        onClicked: function(mouse) {
          if (mouse.button === Qt.RightButton) root.close()
          else root.launchBtop()
        }
      }

      Column {
        id: content
        width: parent.width
        spacing: Style.space(12)

        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: strings.t("title")
          color: root.contentForeground
          horizontalAlignment: Text.AlignHCenter
          font.family: root.contentFontFamily
          font.pixelSize: Style.font.title
          font.bold: true
        }

        MetricRow {
          icon: "󰍛"
          label: strings.t("label.cpu")
          primaryValue: root.formatPercent(root.cpuUsage) + " |"
          detailValue: root.formatTemp(root.cpuTemperature)
          percent: root.cpuUsage
        }

        MetricRow {
          icon: "󰘚"
          label: strings.t("label.mem")
          primaryValue: root.formatPercent(root.memoryUsage) + " |"
          detailValue: root.formatBytes(root.memoryUsedBytes) + "/" + root.formatBytes(root.memoryTotalBytes)
          percent: root.memoryUsage
        }

        MetricRow {
          icon: "󰋊"
          label: strings.t("label.disk")
          primaryValue: root.formatPercent(root.diskUsage) + " |"
          detailValue: root.formatBytes(root.diskUsedBytes) + "/" + root.formatBytes(root.diskTotalBytes)
          percent: root.diskUsage
        }

        // Unified GPU row: single GPU, or hybrid system with only one GPU in use
        GpuRow {
          visible: root.gpus.length > 0 && !root.splitGpus
          label: strings.t("label.gpu")
          usage: root.unifiedGpu ? root.unifiedGpu.usage : -1
          temperature: root.unifiedGpu ? root.unifiedGpu.temperature : 0
          gpuEntries: root.gpus
          activeId: root.unifiedGpu ? root.unifiedGpu.id : ""
        }

        // Split GPU rows: hybrid/multi-GPU with 2+ GPUs actively in use simultaneously
        Repeater {
          model: root.splitGpus ? root.activeGpus : []

          GpuRow {
            required property var modelData
            required property int index
            label: strings.t("label.gpuIndexed").arg(Commons.I18n.formatNumber(index + 1, 0))
            usage: modelData ? modelData.usage : -1
            temperature: modelData ? modelData.temperature : 0
            gpuEntries: modelData ? [modelData] : []
            activeId: modelData ? modelData.id : ""
          }
        }

        // Active network connections only (ETH/WIFI, or ETH-1/WIFI-1 when multiple)
        Repeater {
          model: root.netLinks

          NetworkRow {
            required property var modelData
            link: modelData
          }
        }
      }
    }
  }

  component MetricRow: Column {
    id: metric
    property string icon: ""
    property string label: ""
    property string primaryValue: ""
    property string detailValue: ""
    property real percent: 0
    width: parent ? parent.width : 0
    spacing: Style.space(4)

    Row {
      width: parent.width
      Text {
        width: Style.space(18)
        textFormat: Text.PlainText
        text: metric.icon
        color: Commons.Color.accent
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
      Text {
        width: root.baseLabelColWidth
        textFormat: Text.PlainText
        text: metric.label
        color: root.contentForeground
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }
      Item {
        width: Style.space(48)
        implicitHeight: primaryText.implicitHeight

        Text {
          id: primaryText
          width: Style.space(44)
          textFormat: Text.PlainText
          text: metric.primaryValue
          color: root.contentForeground
          horizontalAlignment: Text.AlignRight
          font.family: root.contentFontFamily
          font.pixelSize: Style.font.body
        }
      }
      Text {
        width: parent.width - root.baseLabelColWidth - Style.space(66)
        textFormat: Text.PlainText
        text: metric.detailValue
        color: root.contentForeground
        elide: Text.ElideRight
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
    }

    Rectangle {
      width: parent.width
      height: Style.space(5)
      radius: height / 2
      color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)
      Rectangle {
        width: parent.width * root.clamp(metric.percent, 0, 100) / 100
        height: parent.height
        radius: parent.radius
        color: Commons.Color.accent
        Behavior on width { NumberAnimation { duration: Style.duration(250); easing.type: Easing.OutCubic } }
      }
    }
  }

  component GpuRow: Column {
    id: gpuMetric
    property string label: "GPU:"
    property int usage: -1
    property int temperature: 0
    property var gpuEntries: []
    property string activeId: ""
    readonly property real labelColWidth: label.length > 5 ? Math.max(root.baseLabelColWidth, Style.space(58)) : root.baseLabelColWidth
    width: parent ? parent.width : 0
    spacing: Style.space(4)

    Row {
      width: parent.width
      Text {
        width: Style.space(18)
        textFormat: Text.PlainText
        text: "󰢮"
        color: Commons.Color.accent
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
      Text {
        width: gpuMetric.labelColWidth
        textFormat: Text.PlainText
        text: gpuMetric.label
        color: root.contentForeground
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }
      Item {
        width: Style.space(48)
        implicitHeight: gpuPrimaryText.implicitHeight

        Text {
          id: gpuPrimaryText
          width: Style.space(44)
          textFormat: Text.PlainText
          text: (gpuMetric.usage >= 0 ? root.formatPercent(gpuMetric.usage) : "—") + " |"
          color: root.contentForeground
          horizontalAlignment: Text.AlignRight
          font.family: root.contentFontFamily
          font.pixelSize: Style.font.body
        }
      }
      Text {
        width: parent.width - gpuMetric.labelColWidth - Style.space(66)
        textFormat: Text.PlainText
        text: root.formatTemp(gpuMetric.temperature)
        color: root.contentForeground
        elide: Text.ElideRight
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
    }

    // Real GPU names; active GPU is highlighted in the Omarchy theme accent color,
    // while idle GPUs in unified hybrid mode remain dimmed.
    Flow {
      width: parent.width
      spacing: 0
      visible: gpuMetric.gpuEntries.length > 0

      Repeater {
        model: gpuMetric.gpuEntries

        Row {
          id: gpuNameItem
          required property var modelData
          required property int index
          readonly property bool highlighted: modelData && (modelData.id === gpuMetric.activeId || modelData.inUse)
          spacing: 0

          Text {
            visible: gpuNameItem.index > 0
            textFormat: Text.PlainText
            text: " | "
            color: root.contentForeground
            opacity: 0.35
            font.family: root.contentFontFamily
            font.pixelSize: Style.font.caption
          }

          Text {
            textFormat: Text.PlainText
            text: gpuNameItem.modelData ? gpuNameItem.modelData.name : ""
            color: gpuNameItem.highlighted ? Commons.Color.accent : root.contentForeground
            opacity: gpuNameItem.highlighted ? 0.92 : 0.48
            font.family: root.contentFontFamily
            font.pixelSize: Style.font.caption
            font.bold: gpuNameItem.highlighted && gpuMetric.gpuEntries.length > 1
          }
        }
      }
    }

    Rectangle {
      width: parent.width
      height: Style.space(5)
      radius: height / 2
      color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)
      Rectangle {
        width: parent.width * root.clamp(Math.max(gpuMetric.usage, 0), 0, 100) / 100
        height: parent.height
        radius: parent.radius
        color: Commons.Color.accent
        Behavior on width { NumberAnimation { duration: Style.duration(250); easing.type: Easing.OutCubic } }
      }
    }
  }

  component NetworkRow: Column {
    id: networkMetric
    property var link: null
    width: parent ? parent.width : 0
    spacing: Style.space(4)

    readonly property string linkIcon: !link ? "󰲝"
      : (link.kind === "wifi" ? "󰖩" : (link.kind === "eth" ? "󰈀" : "󰲝"))
    readonly property string linkLabel: link && link.label ? (link.label + ":") : "NET:"
    readonly property real labelColWidth: linkLabel.length > 5 ? Math.max(root.baseLabelColWidth, Style.space(62)) : root.baseLabelColWidth
    readonly property bool activeBar: !!(link && link.downloadActive)
    readonly property int linkUsage: link ? root.clamp(link.usage, 0, 100) : 0
    readonly property real downRate: link ? link.downloadRate : 0
    readonly property real upRate: link ? link.uploadRate : 0

    Row {
      width: parent.width
      Text {
        width: Style.space(18)
        textFormat: Text.PlainText
        text: networkMetric.linkIcon
        color: Commons.Color.accent
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
      Text {
        width: networkMetric.labelColWidth
        textFormat: Text.PlainText
        text: networkMetric.linkLabel
        color: root.contentForeground
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }
      Text {
        width: parent.width - networkMetric.labelColWidth - Style.space(18)
        textFormat: Text.PlainText
        text: (networkMetric.activeBar && networkMetric.linkUsage > 0 ? root.formatPercent(networkMetric.linkUsage) + " - " : "")
          + root.formatRate(networkMetric.downRate) + " ▼ | ▲ " + root.formatRate(networkMetric.upRate)
        color: root.contentForeground
        elide: Text.ElideRight
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }
    }

    Rectangle {
      visible: networkMetric.activeBar
      width: parent.width
      height: Style.space(5)
      radius: height / 2
      color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)
      Rectangle {
        width: parent.width * networkMetric.linkUsage / 100
        height: parent.height
        radius: parent.radius
        color: Commons.Color.accent
        Behavior on width { NumberAnimation { duration: Style.duration(250); easing.type: Easing.OutCubic } }
      }
    }
  }
}
