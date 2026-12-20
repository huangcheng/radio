import { useCallback, useEffect, useMemo, useState } from "react"
import { useNavigate } from "@tanstack/react-router"
import { Plus, Trash2 } from "lucide-react"

import {
  activatePlaylist,
  deletePlaylist,
  getLibrary,
  getMe,
  getPlaylists,
  logout,
  savePlaylist,
  type LibraryTrack,
  type MePayload,
  type PlaylistInfo,
} from "@/api"
import { AdminShell } from "@/components/admin-shell"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { cn } from "@/lib/utils"

function slugify(name: string) {
  const base = name
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 64)
  return base || "playlist"
}

export function PlaylistsPage() {
  const nav = useNavigate()
  const [me, setMe] = useState<MePayload | null>(null)
  const [items, setItems] = useState<PlaylistInfo[]>([])
  const [active, setActive] = useState("all")
  const [library, setLibrary] = useState<LibraryTrack[]>([])
  const [selectedSlug, setSelectedSlug] = useState<string>("all")
  const [name, setName] = useState("All tracks")
  const [selectedTracks, setSelectedTracks] = useState<string[]>([])
  const [error, setError] = useState<string | null>(null)
  const [message, setMessage] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [filter, setFilter] = useState("")

  const refresh = useCallback(async () => {
    const [pl, lib] = await Promise.all([getPlaylists(), getLibrary()])
    setItems(pl.playlists)
    setActive(pl.active)
    setLibrary(lib.tracks)
    return pl
  }, [])

  useEffect(() => {
    let cancelled = false
    ;(async () => {
      try {
        const user = await getMe()
        const pl = await refresh()
        if (cancelled) return
        setMe(user)
        const current = pl.playlists.find((p) => p.slug === pl.active) || pl.playlists[0]
        if (current) {
          setSelectedSlug(current.slug)
          setName(current.name)
          setSelectedTracks(current.tracks ? [...current.tracks] : [])
        }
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
  }, [nav, refresh])

  const selected = useMemo(
    () => items.find((p) => p.slug === selectedSlug),
    [items, selectedSlug],
  )
  const isAll = selectedSlug === "all"

  const filteredLibrary = useMemo(() => {
    const q = filter.trim().toLowerCase()
    if (!q) return library
    return library.filter(
      (t) => t.path.toLowerCase().includes(q) || t.name.toLowerCase().includes(q),
    )
  }, [library, filter])

  function selectPlaylist(p: PlaylistInfo) {
    setSelectedSlug(p.slug)
    setName(p.name)
    setSelectedTracks(p.tracks ? [...p.tracks] : [])
    setMessage(null)
    setError(null)
  }

  function toggleTrack(path: string) {
    if (isAll) return
    setSelectedTracks((prev) =>
      prev.includes(path) ? prev.filter((p) => p !== path) : [...prev, path],
    )
  }

  function moveTrack(path: string, dir: -1 | 1) {
    setSelectedTracks((prev) => {
      const i = prev.indexOf(path)
      if (i < 0) return prev
      const j = i + dir
      if (j < 0 || j >= prev.length) return prev
      const next = [...prev]
      ;[next[i], next[j]] = [next[j], next[i]]
      return next
    })
  }

  async function onSave() {
    setBusy(true)
    setError(null)
    setMessage(null)
    try {
      const slug = isAll ? "all" : selectedSlug
      const pl = await savePlaylist(slug, name, isAll ? null : selectedTracks)
      setItems(pl.playlists)
      setActive(pl.active)
      setMessage(`Saved “${name}”.`)
    } catch (err) {
      setError(err instanceof Error ? err.message : "save failed")
    } finally {
      setBusy(false)
    }
  }

  async function onCreate() {
    const base = slugify(name || "playlist")
    let slug = base
    let n = 2
    const existing = new Set(items.map((p) => p.slug))
    while (existing.has(slug)) {
      slug = `${base}-${n}`
      n += 1
    }
    setBusy(true)
    setError(null)
    try {
      const pl = await savePlaylist(slug, name.trim() || slug, selectedTracks)
      setItems(pl.playlists)
      setActive(pl.active)
      const created = pl.playlists.find((p) => p.slug === slug)
      if (created) selectPlaylist(created)
      setMessage(`Created “${slug}”.`)
    } catch (err) {
      setError(err instanceof Error ? err.message : "create failed")
    } finally {
      setBusy(false)
    }
  }

  async function onActivate() {
    setBusy(true)
    setError(null)
    try {
      const pl = await activatePlaylist(selectedSlug)
      setItems(pl.playlists)
      setActive(pl.active)
      setMessage(`Now playing playlist “${selectedSlug}”.`)
    } catch (err) {
      setError(err instanceof Error ? err.message : "activate failed")
    } finally {
      setBusy(false)
    }
  }

  async function onDelete() {
    if (isAll) return
    if (!window.confirm(`Delete playlist “${selectedSlug}”?`)) return
    setBusy(true)
    setError(null)
    try {
      const pl = await deletePlaylist(selectedSlug)
      setItems(pl.playlists)
      setActive(pl.active)
      const next = pl.playlists.find((p) => p.slug === pl.active) || pl.playlists[0]
      if (next) selectPlaylist(next)
      setMessage("Playlist deleted.")
    } catch (err) {
      setError(err instanceof Error ? err.message : "delete failed")
    } finally {
      setBusy(false)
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

  return (
    <AdminShell
      title="Playlists"
      description="Compose ordered playlists and switch what the live station plays. Everyone on /stream hears the same active playlist."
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

      <div className="grid gap-4 lg:grid-cols-[240px_1fr]">
        <section className="rounded-xl border border-border bg-card p-4">
          <div className="mb-3 flex items-center justify-between gap-2">
            <h2 className="text-sm font-medium">Saved</h2>
            <Button
              type="button"
              size="xs"
              variant="outline"
              disabled={busy}
              onClick={() => {
                setSelectedSlug("")
                setName("New playlist")
                setSelectedTracks([])
              }}
            >
              <Plus className="size-3.5" />
              New
            </Button>
          </div>
          <ul className="space-y-1">
            {items.map((p) => (
              <li key={p.slug}>
                <button
                  type="button"
                  onClick={() => selectPlaylist(p)}
                  className={cn(
                    "flex w-full items-center justify-between rounded-lg px-2.5 py-2 text-left text-sm",
                    selectedSlug === p.slug
                      ? "bg-accent text-accent-foreground"
                      : "hover:bg-muted/60",
                  )}
                >
                  <span className="truncate">{p.name}</span>
                  {p.active ? (
                    <span className="font-mono text-[10px] tracking-wide text-muted-foreground uppercase">
                      live
                    </span>
                  ) : null}
                </button>
              </li>
            ))}
          </ul>
          <p className="mt-3 font-mono text-[11px] text-muted-foreground">
            Active: {active}
          </p>
        </section>

        <section className="space-y-4 rounded-xl border border-border bg-card p-5">
          <div className="flex flex-wrap items-end gap-3">
            <label className="grid min-w-[12rem] flex-1 gap-1 text-sm">
              <span className="text-xs text-muted-foreground">Name</span>
              <Input value={name} onChange={(e) => setName(e.target.value)} disabled={busy} />
            </label>
            {!isAll && selectedSlug ? (
              <label className="grid min-w-[10rem] gap-1 text-sm">
                <span className="text-xs text-muted-foreground">Slug</span>
                <Input value={selectedSlug} disabled className="font-mono text-xs" />
              </label>
            ) : null}
            <div className="flex flex-wrap gap-2">
              {selectedSlug ? (
                <Button type="button" onClick={() => void onSave()} disabled={busy}>
                  Save
                </Button>
              ) : (
                <Button type="button" onClick={() => void onCreate()} disabled={busy || !name.trim()}>
                  Create
                </Button>
              )}
              {selectedSlug ? (
                <Button
                  type="button"
                  variant="secondary"
                  onClick={() => void onActivate()}
                  disabled={busy || selected?.active}
                >
                  Set live
                </Button>
              ) : null}
              {selectedSlug && !isAll ? (
                <Button
                  type="button"
                  variant="destructive"
                  onClick={() => void onDelete()}
                  disabled={busy}
                >
                  <Trash2 className="size-4" />
                  Delete
                </Button>
              ) : null}
            </div>
          </div>

          {isAll ? (
            <p className="text-sm text-muted-foreground">
              The built-in <span className="font-mono">all</span> playlist always follows the
              full library scan order. Create a named playlist to pick and reorder tracks.
            </p>
          ) : (
            <>
              <div>
                <h3 className="text-sm font-medium">
                  Playlist order ({selectedTracks.length})
                </h3>
                <ul className="mt-2 max-h-48 space-y-1 overflow-auto rounded-lg border border-border p-2 font-mono text-[12px]">
                  {selectedTracks.length === 0 ? (
                    <li className="text-muted-foreground">No tracks yet — pick from the library below.</li>
                  ) : (
                    selectedTracks.map((path) => (
                      <li
                        key={path}
                        className="flex items-center justify-between gap-2 rounded px-2 py-1 hover:bg-muted/50"
                      >
                        <span className="truncate">{path}</span>
                        <span className="flex shrink-0 gap-1">
                          <Button
                            type="button"
                            size="xs"
                            variant="ghost"
                            onClick={() => moveTrack(path, -1)}
                          >
                            ↑
                          </Button>
                          <Button
                            type="button"
                            size="xs"
                            variant="ghost"
                            onClick={() => moveTrack(path, 1)}
                          >
                            ↓
                          </Button>
                          <Button
                            type="button"
                            size="xs"
                            variant="ghost"
                            onClick={() => toggleTrack(path)}
                          >
                            Remove
                          </Button>
                        </span>
                      </li>
                    ))
                  )}
                </ul>
              </div>

              <div>
                <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
                  <h3 className="text-sm font-medium">Library</h3>
                  <Input
                    className="max-w-xs"
                    placeholder="Filter tracks…"
                    value={filter}
                    onChange={(e) => setFilter(e.target.value)}
                  />
                </div>
                <ul className="max-h-72 space-y-0.5 overflow-auto rounded-lg border border-border p-2 font-mono text-[12px]">
                  {filteredLibrary.map((t) => {
                    const on = selectedTracks.includes(t.path)
                    return (
                      <li key={t.path}>
                        <button
                          type="button"
                          onClick={() => toggleTrack(t.path)}
                          className={cn(
                            "flex w-full items-center gap-2 rounded px-2 py-1.5 text-left",
                            on ? "bg-accent/80" : "hover:bg-muted/50",
                          )}
                        >
                          <span className="w-4 shrink-0 text-center">{on ? "✓" : ""}</span>
                          <span className="truncate">{t.path}</span>
                        </button>
                      </li>
                    )
                  })}
                </ul>
              </div>
            </>
          )}

          <p className="font-mono text-[11px] text-muted-foreground">
            Stream URL tip:{" "}
            <span className="text-foreground">
              /stream?playlist={selectedSlug || "slug"}
            </span>{" "}
            switches the station for everyone, then plays.
          </p>
        </section>
      </div>
    </AdminShell>
  )
}
