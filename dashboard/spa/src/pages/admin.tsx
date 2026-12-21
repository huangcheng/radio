import { useEffect, useState } from "react"
import { useNavigate } from "@tanstack/react-router"

import {
  getFullConfig,
  getFullStatus,
  getHealthz,
  getMe,
  logout,
  skipTrack,
  type FullConfigPayload,
  type FullStatusPayload,
  type HealthzPayload,
  type MePayload,
} from "@/api"
import { AdminShell } from "@/components/admin-shell"
import { Button } from "@/components/ui/button"

export function AdminPage() {
  const nav = useNavigate()
  const [me, setMe] = useState<MePayload | null>(null)
  const [status, setStatus] = useState<FullStatusPayload | null>(null)
  const [health, setHealth] = useState<HealthzPayload | null>(null)
  const [config, setConfig] = useState<FullConfigPayload | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [skipping, setSkipping] = useState(false)
  const [message, setMessage] = useState<string | null>(null)

  useEffect(() => {
    let cancelled = false
    ;(async () => {
      try {
        const [user, s, h, c] = await Promise.all([
          getMe(),
          getFullStatus(),
          getHealthz(),
          getFullConfig(),
        ])
        if (cancelled) return
        setMe(user)
        setStatus(s)
        setHealth(h)
        setConfig(c)
      } catch (err) {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : "failed to load")
          nav({ to: "/login" })
        }
      }
    })()
    return () => {
      cancelled = true
    }
  }, [nav])

  useEffect(() => {
    if (!me) return
    let cancelled = false
    const tick = async () => {
      try {
        const [s, h] = await Promise.all([getFullStatus(), getHealthz()])
        if (cancelled) return
        setStatus(s)
        setHealth(h)
        setError(null)
      } catch (err) {
        if (!cancelled) setError(err instanceof Error ? err.message : "status unavailable")
      }
    }
    const id = window.setInterval(() => void tick(), 4000)
    return () => {
      cancelled = true
      window.clearInterval(id)
    }
  }, [me])

  async function refreshStatus() {
    const [s, h] = await Promise.all([getFullStatus(), getHealthz()])
    setStatus(s)
    setHealth(h)
  }

  async function onSkip() {
    setSkipping(true)
    setMessage(null)
    setError(null)
    try {
      await skipTrack()
      // Decoder teardown is async; brief pause before refresh.
      await new Promise((r) => setTimeout(r, 400))
      await refreshStatus()
      setMessage("Skipped to next track.")
    } catch (err) {
      setError(err instanceof Error ? err.message : "skip failed")
    } finally {
      setSkipping(false)
    }
  }

  async function onLogout() {
    try {
      await logout()
    } finally {
      nav({ to: "/login" })
    }
  }

  if (!me) {
    return (
      <div className="flex min-h-svh items-center justify-center text-sm text-muted-foreground">
        {error || "Loading…"}
      </div>
    )
  }

  const listeners = status?.listeners || {}
  const listenerTotal = Object.values(listeners).reduce((a, b) => a + b, 0)
  const canSkip = Boolean(status?.now_playing)

  return (
    <AdminShell
      title="Overview"
      description="Station health, now playing, and playlist control."
      username={me.username}
      onLogout={onLogout}
    >
      {error ? (
        <p className="rounded-lg border border-destructive/40 bg-destructive/10 px-3 py-2 text-sm text-destructive">
          {error}
        </p>
      ) : null}
      {message ? (
        <p className="rounded-lg border border-border bg-card px-3 py-2 text-sm text-muted-foreground">
          {message}
        </p>
      ) : null}

      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <Stat
          label="Station"
          value={health?.station === "up" ? "Up" : "Down"}
          hint={health?.station_url}
        />
        <Stat
          label="Now playing"
          value={status?.now_playing?.title || "Idle"}
          hint={status?.now_playing?.file}
        />
        <Stat
          label="Active playlist"
          value={status?.active_playlist || "all"}
          hint={`${status?.playlist?.length ?? 0} tracks in rotation`}
        />
        <Stat label="Listeners" value={String(listenerTotal)} hint="All formats" />
      </div>

      <section className="rounded-xl border border-border bg-card p-5">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 className="text-[17px] font-medium">Playback</h2>
            <p className="mt-1 text-sm text-muted-foreground">
              Skip ends the current decoder and starts the next queued track.
            </p>
          </div>
          <Button type="button" onClick={() => void onSkip()} disabled={!canSkip || skipping}>
            {skipping ? "Skipping…" : "Skip track"}
          </Button>
        </div>
      </section>

      <section className="rounded-xl border border-border bg-card p-5">
        <h2 className="text-[17px] font-medium">Station config</h2>
        <p className="mt-1 text-sm text-muted-foreground">
          From private station <span className="font-mono">GET /config</span> (includes{" "}
          <span className="font-mono">music_dir</span>).
        </p>
        {config ? (
          <dl className="mt-4 grid gap-3 sm:grid-cols-2">
            <Row label="Station name" value={config.station_name} />
            <Row label="Music dir" value={config.music_dir} mono />
            <Row
              label="WebDAV"
              value={
                config.webdav_enabled
                  ? config.webdav_url || "enabled"
                  : "off"
              }
              mono
            />
            <Row label="Formats" value={config.formats.join(", ")} mono />
            <Row label="Default format" value={config.default_format} mono />
            <Row label="Bitrate" value={`${config.bitrate_kbps} kbps`} />
            <Row label="Scan interval" value={`${config.scan_interval_ms} ms`} />
            <Row label="Stream URL" value={config.stream_url} mono />
          </dl>
        ) : (
          <p className="mt-4 text-sm text-muted-foreground">Loading config…</p>
        )}
      </section>

      {status?.playlist?.length ? (
        <section className="rounded-xl border border-border bg-card p-5">
          <h2 className="text-[17px] font-medium">Playlist</h2>
          <p className="mt-1 text-sm text-muted-foreground">
            {status.playlist.length} tracks · index {status.current_index ?? "—"}
          </p>
          <ul className="mt-4 max-h-72 space-y-2 overflow-auto font-mono text-[12px] text-muted-foreground">
            {status.playlist.map((t, i) => (
              <li
                key={`${t.file}-${i}`}
                className={i === status.current_index ? "text-foreground" : undefined}
              >
                {String(i).padStart(2, "0")} · {t.title}
              </li>
            ))}
          </ul>
        </section>
      ) : null}
    </AdminShell>
  )
}

function Stat({ label, value, hint }: { label: string; value: string; hint?: string }) {
  return (
    <div className="rounded-xl border border-border bg-card p-5">
      <p className="font-mono text-[10px] tracking-[0.12em] text-muted-foreground uppercase">
        {label}
      </p>
      <p className="mt-2 truncate text-xl font-medium tracking-[-0.02em]">{value}</p>
      {hint ? <p className="mt-1 truncate font-mono text-[11px] text-muted-foreground">{hint}</p> : null}
    </div>
  )
}

function Row({ label, value, mono }: { label: string; value: string; mono?: boolean }) {
  return (
    <div>
      <dt className="text-xs text-muted-foreground">{label}</dt>
      <dd className={"mt-1 text-sm break-all " + (mono ? "font-mono text-[12px]" : "")}>{value}</dd>
    </div>
  )
}
