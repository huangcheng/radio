import { useCallback, useEffect, useRef, useState, type DragEvent } from "react"
import { useNavigate } from "@tanstack/react-router"
import { Trash2, Upload } from "lucide-react"

import {
  deleteLibraryFile,
  getLibrary,
  getMe,
  logout,
  uploadLibraryFile,
  type LibraryTrack,
  type MePayload,
} from "@/api"
import { AdminShell } from "@/components/admin-shell"
import { Button } from "@/components/ui/button"
import { cn } from "@/lib/utils"

const AUDIO_EXT = new Set([
  ".mp3",
  ".flac",
  ".wav",
  ".m4a",
  ".aac",
  ".ogg",
  ".opus",
  ".wma",
  ".aiff",
  ".aif",
  ".alac",
  ".mp4",
])

const ACCEPT =
  ".mp3,.flac,.wav,.m4a,.aac,.ogg,.opus,.wma,.aiff,.aif,.alac,.mp4,audio/*"

function formatBytes(n: number) {
  if (n < 1024) return `${n} B`
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`
  return `${(n / (1024 * 1024)).toFixed(1)} MB`
}

function isAudioFile(file: File) {
  if (file.type.startsWith("audio/")) return true
  const dot = file.name.lastIndexOf(".")
  if (dot < 0) return false
  return AUDIO_EXT.has(file.name.slice(dot).toLowerCase())
}

export function LibraryPage() {
  const nav = useNavigate()
  const inputRef = useRef<HTMLInputElement | null>(null)
  const dragDepth = useRef(0)
  const [me, setMe] = useState<MePayload | null>(null)
  const [musicDir, setMusicDir] = useState("")
  const [tracks, setTracks] = useState<LibraryTrack[]>([])
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState<string | null>(null)
  const [dragging, setDragging] = useState(false)

  const refresh = useCallback(async () => {
    const lib = await getLibrary()
    setMusicDir(lib.music_dir)
    setTracks(lib.tracks)
  }, [])

  useEffect(() => {
    let cancelled = false
    ;(async () => {
      try {
        const user = await getMe()
        if (cancelled) return
        setMe(user)
        await refresh()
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

  async function onLogout() {
    try {
      await logout()
    } finally {
      nav({ to: "/login" })
    }
  }

  async function uploadFiles(fileList: File[] | FileList | null) {
    if (!fileList || (Array.isArray(fileList) ? fileList.length === 0 : fileList.length === 0)) {
      return
    }
    const all = Array.from(fileList as FileList | File[])
    const files = all.filter(isAudioFile)
    if (!files.length) {
      setError("Drop audio files (FLAC, MP3, WAV, AAC, …).")
      setMessage(null)
      return
    }
    setBusy(true)
    setError(null)
    setMessage(null)
    try {
      const uploaded: string[] = []
      for (const file of files) {
        await uploadLibraryFile(file)
        uploaded.push(file.name)
      }
      await refresh()
      const skipped = all.length - files.length
      const base =
        uploaded.length === 1
          ? `Uploaded ${uploaded[0]}. Station rescans within a few seconds.`
          : `Uploaded ${uploaded.length} files. Station rescans within a few seconds.`
      setMessage(skipped > 0 ? `${base} Skipped ${skipped} non-audio.` : base)
    } catch (err) {
      setError(err instanceof Error ? err.message : "upload failed")
    } finally {
      setBusy(false)
      if (inputRef.current) inputRef.current.value = ""
    }
  }

  function onDragEnter(e: DragEvent) {
    e.preventDefault()
    e.stopPropagation()
    dragDepth.current += 1
    if (e.dataTransfer.types.includes("Files")) setDragging(true)
  }

  function onDragLeave(e: DragEvent) {
    e.preventDefault()
    e.stopPropagation()
    dragDepth.current = Math.max(0, dragDepth.current - 1)
    if (dragDepth.current === 0) setDragging(false)
  }

  function onDragOver(e: DragEvent) {
    e.preventDefault()
    e.stopPropagation()
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy"
  }

  function onDrop(e: DragEvent) {
    e.preventDefault()
    e.stopPropagation()
    dragDepth.current = 0
    setDragging(false)
    if (busy) return
    void uploadFiles(e.dataTransfer.files)
  }

  async function onDelete(path: string) {
    if (!window.confirm(`Delete ${path}?`)) return
    setBusy(true)
    setError(null)
    setMessage(null)
    try {
      await deleteLibraryFile(path)
      await refresh()
      setMessage(`Deleted ${path}`)
    } catch (err) {
      setError(err instanceof Error ? err.message : "delete failed")
    } finally {
      setBusy(false)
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
      title="Library"
      description="Drop audio onto this page, or use Upload. Changes appear after the next library scan."
      username={me.username}
      onLogout={onLogout}
    >
      <input
        ref={inputRef}
        type="file"
        className="hidden"
        accept={ACCEPT}
        multiple
        onChange={(e) => void uploadFiles(e.target.files)}
      />

      <div
        className={cn(
          "relative flex flex-col gap-4 rounded-xl border border-dashed p-1 transition-colors",
          dragging
            ? "border-primary bg-primary/8"
            : "border-transparent",
        )}
        onDragEnter={onDragEnter}
        onDragLeave={onDragLeave}
        onDragOver={onDragOver}
        onDrop={onDrop}
      >
        {dragging ? (
          <div
            className="pointer-events-none absolute inset-0 z-10 flex items-center justify-center rounded-xl bg-background/70 backdrop-blur-[2px]"
            aria-hidden
          >
            <p className="rounded-md border border-primary bg-card px-4 py-2 text-sm font-medium text-foreground shadow-sm">
              Drop audio to upload
            </p>
          </div>
        ) : null}

        <div className="flex flex-col gap-4 px-1 pt-1 sm:flex-row sm:items-center sm:justify-between">
          <p className="font-mono text-[12px] break-all text-muted-foreground">{musicDir || "…"}</p>
          <Button disabled={busy} onClick={() => inputRef.current?.click()}>
            <Upload className="size-4" />
            Upload
          </Button>
        </div>

        {error ? <p className="px-1 text-sm text-destructive">{error}</p> : null}
        {message ? <p className="px-1 text-sm text-success">{message}</p> : null}

        <section className="overflow-hidden rounded-xl border border-border bg-card">
          <div className="flex items-center justify-between border-b border-border px-5 py-3">
            <h2 className="text-[17px] font-medium">Tracks</h2>
            <span className="font-mono text-[11px] text-muted-foreground">{tracks.length}</span>
          </div>
          {tracks.length === 0 ? (
            <button
              type="button"
              disabled={busy}
              onClick={() => inputRef.current?.click()}
              className="flex w-full flex-col items-center gap-2 px-5 py-14 text-center transition-colors hover:bg-muted/40 disabled:opacity-60"
            >
              <Upload className="size-5 text-muted-foreground" />
              <p className="text-sm text-muted-foreground">
                Drag audio here, or click to choose files.
              </p>
              <p className="font-mono text-[11px] text-muted-foreground/80">
                FLAC · MP3 · WAV · AAC · OGG
              </p>
            </button>
          ) : (
            <ul className="divide-y divide-border">
              {tracks.map((t) => (
                <li
                  key={t.path}
                  className="flex items-center gap-3 px-5 py-3 text-sm hover:bg-muted/40"
                >
                  <div className="min-w-0 flex-1">
                    <p className="truncate font-medium">{t.name}</p>
                    <p className="truncate font-mono text-[11px] text-muted-foreground">
                      {t.path} · {formatBytes(t.size)}
                    </p>
                  </div>
                  <Button
                    variant="ghost"
                    size="icon"
                    disabled={busy}
                    aria-label={`Delete ${t.name}`}
                    onClick={() => void onDelete(t.path)}
                  >
                    <Trash2 className="size-4 text-destructive" />
                  </Button>
                </li>
              ))}
            </ul>
          )}
        </section>
      </div>
    </AdminShell>
  )
}
