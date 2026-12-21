import { useEffect, useRef, useState } from "react"
import { Link } from "@tanstack/react-router"

import CRTEffect from "vault66-crt-effect"
import "vault66-crt-effect/style.css"

import { getHealthz, getMe, getStatus } from "@/api"
import {
  ListenTestCard,
  type ListenCardModel,
} from "@/components/listen-test-card"
import { ThemeToggle } from "@/components/theme"
import { Button } from "@/components/ui/button"
import { cn } from "@/lib/utils"

const BIN_COUNT = 32

function announce(model: ListenCardModel) {
  if (model.mode === "offline") return `${model.station}. Off air.`
  if (model.mode === "idle") return `${model.station}. Standing by.`
  return `${model.station}. Now playing ${model.title}.`
}

export function ListenPage() {
  const audioRef = useRef<HTMLAudioElement | null>(null)
  const audioCtxRef = useRef<AudioContext | null>(null)
  const analyserRef = useRef<AnalyserNode | null>(null)
  const sourceRef = useRef<MediaElementAudioSourceNode | null>(null)
  const startedRef = useRef(false)
  const model = useRef<ListenCardModel>({
    mode: "offline",
    title: "",
    station: "Radio",
    bins: null,
  })

  const [spoken, setSpoken] = useState("Radio. Off air.")
  const [onAir, setOnAir] = useState(false)
  const [station, setStation] = useState("Radio")
  const [signedIn, setSignedIn] = useState(false)

  useEffect(() => {
    getMe()
      .then(() => setSignedIn(true))
      .catch(() => setSignedIn(false))
  }, [])

  useEffect(() => {
    const meta = document.getElementById("theme-color")
    const previous = meta?.getAttribute("content")
    meta?.setAttribute("content", "#7d7d7d")
    return () => {
      if (previous) meta?.setAttribute("content", previous)
    }
  }, [])

  useEffect(() => {
    let cancelled = false
    const tick = async () => {
      try {
        const [status, health] = await Promise.all([getStatus(), getHealthz()])
        if (cancelled) return
        const station = status.station || "Radio"
        const title = status.now_playing?.title?.trim() || ""
        const mode =
          health.station !== "up" ? "offline" : title ? "live" : "idle"
        model.current = {
          ...model.current,
          mode,
          title,
          station,
          bins: mode === "live" ? model.current.bins : null,
        }
        document.title = station
        setStation(station)
        setOnAir(health.station === "up")
        setSpoken(announce(model.current))
      } catch {
        if (cancelled) return
        model.current = {
          ...model.current,
          mode: "offline",
          title: "",
          bins: null,
        }
        setOnAir(false)
        setSpoken(announce(model.current))
      }
    }
    void tick()
    const id = window.setInterval(tick, 4000)
    return () => {
      cancelled = true
      window.clearInterval(id)
    }
  }, [])

  useEffect(() => {
    let alive = true
    let raf = 0
    const data = new Uint8Array(64)
    const bins = new Float32Array(BIN_COUNT)

    const ensureGraph = async () => {
      const audio = audioRef.current
      if (!audio) return
      const Ctx =
        window.AudioContext ||
        (window as unknown as { webkitAudioContext: typeof AudioContext }).webkitAudioContext
      if (!Ctx) return
      if (!audioCtxRef.current) audioCtxRef.current = new Ctx()
      const ctx = audioCtxRef.current
      if (ctx.state === "suspended") await ctx.resume()
      if (!analyserRef.current) {
        const analyser = ctx.createAnalyser()
        analyser.fftSize = 128
        analyser.smoothingTimeConstant = 0.7
        analyserRef.current = analyser
      }
      if (!sourceRef.current) {
        try {
          sourceRef.current = ctx.createMediaElementSource(audio)
          sourceRef.current.connect(analyserRef.current)
          analyserRef.current.connect(ctx.destination)
        } catch {
          analyserRef.current.connect(ctx.destination)
        }
      }
    }

    const start = async () => {
      const audio = audioRef.current
      if (!audio || startedRef.current) return
      startedRef.current = true
      try {
        await ensureGraph()
        await audio.play()
      } catch {
        startedRef.current = false
      }
    }

    const onGesture = () => {
      void start()
    }
    window.addEventListener("pointerdown", onGesture)
    window.addEventListener("keydown", onGesture)

    const draw = () => {
      if (!alive) return
      const audio = audioRef.current
      const analyser = analyserRef.current
      if (audio && !audio.paused && analyser && model.current.mode === "live") {
        analyser.getByteFrequencyData(data)
        for (let i = 0; i < BIN_COUNT; i++) {
          const idx = Math.floor((i / BIN_COUNT) * (data.length - 1))
          const v = data[idx] / 255
          bins[i] = bins[i] * 0.65 + v * 0.35
        }
        model.current.bins = bins
      } else if (model.current.bins) {
        model.current.bins = null
      }
      raf = requestAnimationFrame(draw)
    }
    raf = requestAnimationFrame(draw)

    return () => {
      alive = false
      if (raf) cancelAnimationFrame(raf)
      window.removeEventListener("pointerdown", onGesture)
      window.removeEventListener("keydown", onGesture)
    }
  }, [])

  return (
    <div className="listen-stage relative flex h-svh flex-col overflow-hidden bg-[#7d7d7d]">
      <header className="relative z-20 flex h-10 shrink-0 items-center justify-between gap-3 bg-[#111] px-3.5 font-mono text-[11px] tracking-[0.08em] text-[#c8c8c8] uppercase sm:px-4">
        <div className="flex min-w-0 items-center gap-3">
          <strong className="truncate text-white">{station}</strong>
          <span className="hidden text-[#c8c8c8] sm:inline">Live station</span>
          <span
            className={cn(
              "rounded-full px-2.5 py-0.5",
              onAir ? "bg-[#f2e000] text-[#111]" : "text-[#c8c8c8]",
            )}
          >
            {onAir ? "On air" : "Offline"}
          </span>
        </div>
        <div className="flex shrink-0 items-center gap-1 normal-case tracking-normal">
          {signedIn ? (
            <Button variant="ghost" size="sm" className="h-7 px-2 font-mono text-[11px] tracking-[0.08em] text-[#c8c8c8] uppercase hover:bg-white/10 hover:text-white" asChild>
              <Link to="/dashboard">Dashboard</Link>
            </Button>
          ) : (
            <Button variant="ghost" size="sm" className="h-7 px-2 font-mono text-[11px] tracking-[0.08em] text-[#c8c8c8] uppercase hover:bg-white/10 hover:text-white" asChild>
              <Link to="/login">Sign in</Link>
            </Button>
          )}
          <ThemeToggle />
        </div>
      </header>
      <div className="relative min-h-0 flex-1">
      <CRTEffect
        fill
        theme="custom"
        scanlineColor="#050505"
        scanlineOpacity={0.028}
        scanlineThickness={1}
        scanlineGap={4}
        enableSweep
        sweepStyle="soft"
        sweepDuration={12}
        sweepThickness={14}
        enableCurvature
        curvatureIntensity={0.02}
        enableFlicker
        flickerIntensity={0.02}
        flickerSpeed="low"
      >
        <ListenTestCard model={model} />
      </CRTEffect>
      </div>
      <p className="sr-only" aria-live="polite">
        {spoken}
      </p>
      <audio ref={audioRef} src="/stream?format=mp3" preload="none" crossOrigin="anonymous" />
    </div>
  )
}
