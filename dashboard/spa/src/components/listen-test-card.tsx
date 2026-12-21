import { useEffect, useRef, type MutableRefObject } from "react"

export type ListenCardMode = "live" | "idle" | "offline"

export type ListenCardModel = {
  mode: ListenCardMode
  title: string
  station: string
  bins: Float32Array | null
}

type Props = {
  model: MutableRefObject<ListenCardModel>
}

function fitText(
  ctx: CanvasRenderingContext2D,
  text: string,
  maxWidth: number,
  size: number,
  weight: string,
) {
  let s = size
  const min = Math.max(8, size * 0.55)
  ctx.font = `${weight} ${s}px Helvetica, Arial, sans-serif`
  while (s > min && ctx.measureText(text).width > maxWidth) {
    s -= 0.5
    ctx.font = `${weight} ${s}px Helvetica, Arial, sans-serif`
  }
  let shown = text
  if (ctx.measureText(shown).width > maxWidth) {
    while (shown.length > 1 && ctx.measureText(`${shown}…`).width > maxWidth) {
      shown = shown.slice(0, -1)
    }
    shown = `${shown.trimEnd()}…`
  }
  return { size: s, text: shown }
}

function identLines(model: ListenCardModel) {
  const station = (model.station || "Radio").toUpperCase()
  if (model.mode === "offline") return { title: "NO SIGNAL", second: station }
  if (model.mode === "idle") return { title: "STAND BY", second: station }
  const raw = model.title.trim()
  if (!raw) return { title: "ON AIR", second: station }
  const sep = " - "
  const at = raw.indexOf(sep)
  if (at > 0 && at + sep.length < raw.length) {
    return {
      title: raw.slice(at + sep.length).toUpperCase(),
      second: raw.slice(0, at).toUpperCase(),
    }
  }
  return { title: raw.toUpperCase(), second: station }
}

function drawCard(
  ctx: CanvasRenderingContext2D,
  canvas: HTMLCanvasElement,
  model: ListenCardModel,
  now: number,
  reduceMotion: boolean,
) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2)
  const cssW = canvas.clientWidth
  const cssH = canvas.clientHeight
  if (cssW < 2 || cssH < 2) return

  const bw = Math.floor(cssW * dpr)
  const bh = Math.floor(cssH * dpr)
  if (canvas.width !== bw || canvas.height !== bh) {
    canvas.width = bw
    canvas.height = bh
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
  ctx.fillStyle = "#7d7d7d"
  ctx.fillRect(0, 0, cssW, cssH)

  const cell = Math.min(cssW / 14, cssH / 15)
  const cols = Math.max(8, Math.round(cssW / cell))
  const rows = Math.max(8, Math.round(cssH / cell))
  const cellX = cssW / cols
  const cellY = cssH / rows
  const X = (n: number) => n * cssW
  const W = (n: number) => n * cssW

  ctx.save()
  ctx.beginPath()
  ctx.rect(0, 0, cssW, cssH)
  ctx.clip()

  for (let row = 0; row < rows; row++) {
    for (let col = 0; col < cols; col++) {
      const edge = row === 0 || row === rows - 1 || col === 0 || col === cols - 1
      if (!edge) continue
      ctx.fillStyle = (row + col) % 2 === 0 ? "#f4f4f4" : "#111111"
      ctx.fillRect(col * cellX, row * cellY, cellX + 0.5, cellY + 0.5)
    }
  }

  ctx.fillStyle = "#7d7d7d"
  ctx.fillRect(cellX, cellY, cssW - cellX * 2, cssH - cellY * 2)
  ctx.strokeStyle = "#f2f2f2"
  ctx.lineWidth = Math.max(1, Math.min(cellX, cellY) * 0.045)
  ctx.beginPath()
  for (let col = 2; col < cols - 1; col++) {
    const x = col * cellX
    ctx.moveTo(x, cellY)
    ctx.lineTo(x, cssH - cellY)
  }
  for (let row = 2; row < rows - 1; row++) {
    const y = row * cellY
    ctx.moveTo(cellX, y)
    ctx.lineTo(cssW - cellX, y)
  }
  ctx.stroke()

  const cx = X(0.5)
  const cy = cssH * 0.518
  const outerW = Math.min(W(0.05), cssW * 0.317 * 0.16)
  const innerW = Math.min(W(0.054), cssW * 0.317 * 0.17)
  const leftOuterX = Math.max(X(0.091), cellX + 4)
  const leftInnerX = Math.max(X(0.143), leftOuterX + outerW + 2)
  const barInnerEdge = leftInnerX + innerW + 6
  const r = Math.min(
    cssH * 0.423,
    cssW * 0.317,
    cy - cellY * 1.2,
    cssH - cellY * 1.2 - cy,
    cx - barInnerEdge,
  )
  const Yc = (frac: number) => cy + ((frac - 0.518) / 0.423) * r
  const Hc = (frac: number) => (frac / 0.423) * r
  const Wc = (frac: number) => ((frac * (4 / 3)) / 0.423) * r

  const rightOuterX = Math.min(X(0.856), cssW - cellX - 4 - outerW)
  const rightInnerX = Math.min(X(0.801), rightOuterX - 2 - innerW)
  const bar = (x: number, y: number, w: number, h: number, color: string) => {
    ctx.fillStyle = color
    ctx.fillRect(x, Yc(y), w, Hc(h))
  }
  bar(leftOuterX, 0.103, outerW, 0.398, "#3b9979")
  bar(leftOuterX, 0.501, outerW, 0.398, "#b8577a")
  bar(leftInnerX, 0.103, innerW, 0.141, "#5578d2")
  bar(leftInnerX, 0.76, innerW, 0.139, "#9d7726")
  bar(rightInnerX, 0.103, innerW, 0.141, "#5679d1")
  bar(rightOuterX, 0.103, outerW, 0.398, "#7a8e12")
  bar(rightOuterX, 0.501, outerW, 0.398, "#7a64e4")
  bar(rightInnerX, 0.76, innerW, 0.139, "#9c7823")

  ctx.save()
  ctx.beginPath()
  ctx.arc(cx, cy, r, 0, Math.PI * 2)
  ctx.clip()
  ctx.fillStyle = "#f7f7f7"
  ctx.fillRect(cx - r, cy - r, r * 2, r * 2)

  const left = cx - r
  const d = r * 2

  const identW = Wc(0.217)
  const identH = Hc(0.07)
  const identX = cx - identW / 2
  const identY = Yc(0.101)
  ctx.fillStyle = "#111"
  ctx.fillRect(identX, identY, identW, identH)

  const lines = identLines(model)
  ctx.fillStyle = "#f7f7f7"
  ctx.textAlign = "center"
  ctx.textBaseline = "middle"
  const titleFit = fitText(ctx, lines.title, identW * 0.9, Math.max(11, r * 0.066), "700")
  ctx.font = `700 ${titleFit.size}px Helvetica, Arial, sans-serif`
  ctx.fillText(titleFit.text, cx, identY + identH * 0.4)
  const stationFit = fitText(ctx, lines.second, identW * 0.9, Math.max(8, r * 0.038), "500")
  ctx.font = `500 ${stationFit.size}px Helvetica, Arial, sans-serif`
  ctx.fillText(stationFit.text, cx, identY + identH * 0.72)

  const identBottom = identY + identH
  const burstY = Yc(0.246)
  const burstH = Hc(0.074)
  const earTop = identBottom + r * 0.02
  const earBottom = burstY + burstH
  const stripeHalf = r * 0.74
  ctx.fillStyle = "#111"
  ctx.fillRect(left, earTop, cx - stripeHalf - left, earBottom - earTop)
  ctx.fillRect(cx + stripeHalf, earTop, left + d - (cx + stripeHalf), earBottom - earTop)
  const stripes = 12
  const stripeW = (stripeHalf * 2) / stripes
  for (let i = 0; i < stripes; i++) {
    ctx.fillStyle = i % 2 === 0 ? "#111" : "#f4f4f4"
    ctx.fillRect(cx - stripeHalf + i * stripeW, burstY, stripeW + 0.4, burstH)
  }

  const colors = ["#c3c000", "#00c3c2", "#00c100", "#c400c2", "#c10000", "#0000c2"]
  const barY = Yc(0.32)
  const barH = Hc(0.145)
  colors.forEach((color, i) => {
    ctx.fillStyle = color
    ctx.fillRect(left + (i / 6) * d, barY, d / 6 + 0.6, barH)
  })

  const gratY = Yc(0.5)
  const gratH = Hc(0.178)
  ctx.fillStyle = "#050505"
  ctx.fillRect(left, Yc(0.465), d, gratY + gratH - Yc(0.465))
  ctx.fillStyle = "#f4f4f4"
  ctx.fillRect(left, Yc(0.492), d, Math.max(1, Hc(0.006)))

  const t = now / 1000
  const liveEnergy = model.mode === "offline" ? 0.42 : model.mode === "idle" ? 0.62 : 1
  const groups = 6
  const wedgeLeft = cx - r * 0.74
  const wedgeW = r * 1.48
  const lineCounts = [3, 6, 10, 16, 24, 36]
  const bins = model.bins
  for (let g = 0; g < groups; g++) {
    const gx = wedgeLeft + (g / groups) * wedgeW
    const gw = wedgeW / groups
    const lineCount = lineCounts[g]
    const swing = reduceMotion ? 1 : 0.82 + 0.18 * Math.abs(Math.sin(t * 1.35 + g * 0.9))
    let level = swing * liveEnergy
    if (bins && bins.length > 0 && model.mode === "live") {
      const idx = Math.min(bins.length - 1, Math.floor((g / groups) * bins.length))
      level = 0.28 + 0.72 * Math.min(1, bins[idx] ?? 0)
    }
    const shade = Math.round(196 + 59 * level)
    ctx.fillStyle = `rgb(${shade},${shade},${shade})`
    const duty = g === 0 ? 0.62 : 0.46
    const lineW = Math.max(1, (gw / lineCount) * duty)
    for (let i = 0; i < lineCount; i++) {
      const lx = gx + ((i + 0.5) / lineCount) * gw - lineW / 2
      ctx.fillRect(lx, gratY + gratH * 0.05, lineW, gratH * 0.9)
    }
  }

  ctx.fillStyle = "#f4f4f4"
  const needleW = Math.max(2, r * 0.018)
  ctx.fillRect(cx - r * 0.9, gratY + gratH * 0.3, needleW, gratH * 0.42)
  ctx.fillRect(cx - r * 0.84, gratY + gratH * 0.3, needleW, gratH * 0.42)

  const crossW = Math.max(4, r * 0.055)
  const gap = Math.max(3, r * 0.028)
  ctx.fillStyle = "#111"
  ctx.fillRect(cx - gap / 2 - crossW, barY, crossW, gratY + gratH - barY)
  ctx.fillRect(cx + gap / 2, barY, crossW, gratY + gratH - barY)
  ctx.fillRect(cx - r * 0.16, gratY + gratH * 0.46, r * 0.32, Math.max(3, gratH * 0.08))

  const grayY = gratY + gratH
  const grayH = Hc(0.07)
  const steps = ["#141414", "#454545", "#767676", "#a6a6a6", "#d2d2d2", "#f7f7f7"]
  steps.forEach((color, i) => {
    ctx.fillStyle = color
    ctx.fillRect(left + (i / steps.length) * d, grayY, d / steps.length + 0.6, grayH)
  })

  ctx.fillStyle = "#f7f7f7"
  ctx.fillRect(left, grayY + grayH, d, Yc(0.762) - (grayY + grayH))
  ctx.fillStyle = "#111"
  ctx.fillRect(cx - r * 0.66, Yc(0.762), r * 1.32, Hc(0.062))
  ctx.fillStyle = "#cfc800"
  ctx.fillRect(left, Yc(0.824), d, cy + r - Yc(0.824) + 1)
  ctx.fillStyle = "#c81010"
  ctx.fillRect(cx - r * 0.078, Yc(0.824), r * 0.156, cy + r - Yc(0.824) + 1)
  ctx.restore()

  ctx.beginPath()
  ctx.arc(cx, cy, r, 0, Math.PI * 2)
  ctx.strokeStyle = "#111"
  ctx.lineWidth = Math.max(2, r * 0.014)
  ctx.stroke()

  ctx.restore()
}

export function ListenTestCard({ model }: Props) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null)

  useEffect(() => {
    const canvas = canvasRef.current
    const ctx = canvas?.getContext("2d")
    if (!canvas || !ctx) return
    const motion = window.matchMedia("(prefers-reduced-motion: reduce)")
    let raf = 0
    const draw = (now: number) => {
      drawCard(ctx, canvas, model.current, now, motion.matches)
      raf = requestAnimationFrame(draw)
    }
    raf = requestAnimationFrame(draw)
    return () => cancelAnimationFrame(raf)
  }, [model])

  return <canvas ref={canvasRef} className="block size-full" aria-hidden />
}
