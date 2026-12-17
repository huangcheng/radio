import { useEffect, useRef, useState } from "react"
import { Link } from "@tanstack/react-router"
import { Pause, Play } from "lucide-react"

import { getHealthz, getMe, getStatus } from "@/api"
import {
  ListenRadioScene,
  type ListenSceneSignals,
} from "@/components/listen-radio-scene"
import { ThemeToggle } from "@/components/theme"
import { Button } from "@/components/ui/button"
import { cn } from "@/lib/utils"

const FORMATS = ["mp3", "aac", "flac", "wav"] as const
type Format = (typeof FORMATS)[number]
const BIN_COUNT = 32

function streamSrc(format: Format) {
  return `/stream?format=${format}`
}

export function ListenPage() {
  const audioRef = useRef<HTMLAudioElement | null>(null)
  const audioCtxRef = useRef<AudioContext | null>(null)
  const analyserRef = useRef<AnalyserNode | null>(null)
  const sourceRef = useRef<MediaElementAudioSourceNode | null>(null)
  const rafRef = useRef(0)
  const signals = useRef<ListenSceneSignals>({
    playing: false,
    energy: 0,
    bins: new Float32Array(BIN_COUNT),
  })

  const [playing, setPlaying] = useState(false)
  const [format, setFormat] = useState<Format>("mp3")
  const [station, setStation] = useState("Radio")
  const [live, setLive] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [signedIn, setSignedIn] = useState(false)

  useEffect(() => {
    getMe()
      .then(() => setSignedIn(true))
      .catch(() => setSignedIn(false))
  }, [])

  useEffect(() => {
    let cancelled = false
    const tick = async () => {
      try {
        const [s, h] = await Promise.all([getStatus(), getHealthz()])
        if (cancelled) return
        if (s.station) setStation(s.station)
        setLive(h.station === "up")
        setError(null)
      } catch (err) {
        if (!cancelled) setError(err instanceof Error ? err.message : "status unavailable")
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
    const audio = audioRef.current
    if (!audio) return
    const onPlay = () => {
      setPlaying(true)
      signals.current.playing = true
    }
    const onPause = () => {
      setPlaying(false)
      signals.current.playing = false
      signals.current.energy = 0
      signals.current.bins.fill(0)
    }
    audio.addEventListener("play", onPlay)
    audio.addEventListener("pause", onPause)
    return () => {
      audio.removeEventListener("play", onPlay)
      audio.removeEventListener("pause", onPause)
    }
  }, [])

  useEffect(() => {
    const audio = audioRef.current
    if (!audio) return
    const wasPlaying = !audio.paused
    audio.src = streamSrc(format)
    if (wasPlaying) void audio.play().catch(() => undefined)
  }, [format])

  useEffect(() => {
    let alive = true
    const audio = audioRef.current
    let graphReady = false

    const ensureGraph = async () => {
      if (!playing || !audio || graphReady) return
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
          if (analyserRef.current) analyserRef.current.connect(ctx.destination)
        }
      }
      graphReady = true
    }

    const data = new Uint8Array(64)
    const draw = () => {
      if (!alive) return
      const analyser = analyserRef.current
      const bins = signals.current.bins
      if (playing && analyser) {
        analyser.getByteFrequencyData(data)
        let sum = 0
        for (let i = 0; i < BIN_COUNT; i++) {
          const idx = Math.floor((i / BIN_COUNT) * (data.length - 1))
          const v = data[idx] / 255
          bins[i] = bins[i] * 0.65 + v * 0.35
          sum += bins[i]
        }
        signals.current.energy = Math.min(1, sum / (BIN_COUNT * 0.45))
        signals.current.playing = true
      } else {
        for (let i = 0; i < BIN_COUNT; i++) bins[i] *= 0.92
        signals.current.energy *= 0.9
        signals.current.playing = playing
      }
      rafRef.current = requestAnimationFrame(draw)
    }

    void ensureGraph().finally(() => {
      if (alive) rafRef.current = requestAnimationFrame(draw)
    })

    return () => {
      alive = false
      if (rafRef.current) cancelAnimationFrame(rafRef.current)
    }
  }, [playing])

  async function toggle() {
    const audio = audioRef.current
    if (!audio) return
    if (audio.paused) {
      try {
        if (audioCtxRef.current?.state === "suspended") await audioCtxRef.current.resume()
        await audio.play()
      } catch (err) {
        setError(err instanceof Error ? err.message : "playback failed")
      }
    } else {
      audio.pause()
    }
  }

  return (
    <div className="listen-stage relative flex min-h-svh flex-col overflow-hidden bg-background">
      <div className="listen-atmosphere pointer-events-none absolute inset-0" aria-hidden />

      <ListenRadioScene
        signals={signals}
        className="pointer-events-none absolute inset-0 [&_canvas]:size-full"
      />

      <header className="relative z-10 flex items-center justify-between px-6 py-5 sm:px-10">
        <div className="flex items-center gap-2 font-mono text-[11px] tracking-[0.16em] text-muted-foreground uppercase">
          <span
            className={cn(
              "size-1.5 rounded-full",
              live ? "bg-success" : "bg-muted-foreground/35",
            )}
            aria-hidden
          />
          {live ? "On air" : "Offline"}
        </div>
        <div className="flex items-center gap-1">
          {signedIn ? (
            <Button variant="ghost" size="sm" asChild>
              <Link to="/dashboard">Dashboard</Link>
            </Button>
          ) : (
            <Button variant="ghost" size="sm" asChild>
              <Link to="/login">Sign in</Link>
            </Button>
          )}
          <ThemeToggle />
        </div>
      </header>

      <main className="relative z-10 flex flex-1 flex-col justify-between px-6 pt-6 pb-10 sm:px-10 sm:pt-10 sm:pb-14">
        <div className="max-w-3xl">
          <h1 className="text-[clamp(4rem,14vw,8.5rem)] leading-[0.85] font-medium tracking-[-0.08em]">
            {station}
          </h1>
          <p className="mt-5 max-w-[22ch] text-[15px] leading-relaxed text-muted-foreground sm:text-base">
            Live stream. Press play.
          </p>
        </div>

        <div className="flex flex-col gap-5 sm:flex-row sm:items-end sm:justify-between">
          <div className="flex flex-col items-start gap-4">
            {error ? <p className="text-sm text-destructive">{error}</p> : null}
            <Button
              size="lg"
              onClick={toggle}
              aria-pressed={playing}
              className={cn(
                "min-w-36",
                playing && "shadow-[0_0_36px_color-mix(in_oklch,var(--primary)_35%,transparent)]",
              )}
            >
              {playing ? <Pause className="size-4" /> : <Play className="size-4" />}
              {playing ? "Pause" : "Tune in"}
            </Button>
          </div>

          <div
            className="flex flex-wrap items-center gap-x-1 gap-y-1 font-mono text-[10px] tracking-[0.14em] text-muted-foreground uppercase"
            role="group"
            aria-label="Stream format"
          >
            {FORMATS.map((f, i) => (
              <span key={f} className="inline-flex items-center gap-1">
                {i > 0 ? <span className="text-border" aria-hidden>/</span> : null}
                <button
                  type="button"
                  onClick={() => setFormat(f)}
                  className={cn(
                    "px-1 py-0.5 transition-colors",
                    format === f ? "text-foreground" : "hover:text-foreground/80",
                  )}
                >
                  {f}
                </button>
              </span>
            ))}
          </div>
        </div>

        <audio ref={audioRef} src={streamSrc(format)} preload="none" crossOrigin="anonymous" />
      </main>
    </div>
  )
}
