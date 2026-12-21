export type Track = { file: string; title: string }

/** Public /status — title only, no library paths. */
export type StatusPayload = {
  station: string
  stream_url: string
  listeners: Record<string, number>
  now_playing: { title: string } | null
}

/** Authenticated /api/status/full. */
export type FullStatusPayload = Omit<StatusPayload, "now_playing"> & {
  now_playing: Track | null
  current_index: number | null
  active_playlist?: string
  playlist: Track[]
  queue: Track[]
}

export type HealthzPayload = {
  ok: boolean
  station: "up" | "down"
  station_url: string
}

async function parseError(res: Response): Promise<never> {
  let detail = res.statusText
  try {
    const body = await res.json()
    if (typeof body?.detail === "string") detail = body.detail
  } catch {
    /* ignore */
  }
  throw new Error(detail)
}

export async function api<T>(path: string, init?: RequestInit): Promise<T> {
  const res = await fetch(path, {
    credentials: "include",
    headers: {
      Accept: "application/json",
      ...(init?.body ? { "Content-Type": "application/json" } : {}),
      ...init?.headers,
    },
    ...init,
  })
  if (!res.ok) await parseError(res)
  if (res.status === 204) return undefined as T
  return res.json() as Promise<T>
}

export function getStatus() {
  return api<StatusPayload>("/status")
}

export function getFullStatus() {
  return api<FullStatusPayload>("/api/status/full")
}

export function getHealthz() {
  return api<HealthzPayload>("/healthz")
}

export type MePayload = { id: number; username: string }

export type FullConfigPayload = {
  music_dir: string
  webdav_enabled?: boolean
  webdav_url?: string | null
  formats: string[]
  default_format: string
  bitrate_kbps: number
  scan_interval_ms: number
  stream_url: string
  station_name: string
}

export function login(username: string, password: string) {
  return api<{ token: string; username: string }>("/api/auth/login", {
    method: "POST",
    body: JSON.stringify({ username, password }),
  })
}

export function logout() {
  return api<{ ok: boolean }>("/api/auth/logout", { method: "POST" })
}

export function getMe() {
  return api<MePayload>("/api/auth/me")
}

export function getFullConfig() {
  return api<FullConfigPayload>("/api/config/full")
}

export type LibraryTrack = {
  path: string
  name: string
  size: number
  mtime: number
  source?: "file" | "zip" | "webdav" | "webdav-zip" | string
  zip?: string
}

export type LibraryPayload = {
  music_dir: string
  tracks: LibraryTrack[]
  count: number
}

export function getLibrary() {
  return api<LibraryPayload>("/api/library")
}

export type LibraryUploadResult =
  | LibraryTrack
  | { tracks: LibraryTrack[]; count: number; zip?: string }

export async function uploadLibraryFile(
  file: File,
  relativePath?: string,
): Promise<LibraryUploadResult> {
  const body = new FormData()
  body.append("file", file)
  if (relativePath) body.append("relative_path", relativePath)
  const res = await fetch("/api/library", {
    method: "POST",
    credentials: "include",
    body,
  })
  if (!res.ok) {
    let detail = res.statusText
    try {
      const json = await res.json()
      if (typeof json?.detail === "string") detail = json.detail
    } catch {
      /* ignore */
    }
    throw new Error(detail)
  }
  return res.json() as Promise<LibraryUploadResult>
}

export function deleteLibraryFile(path: string) {
  const q = new URLSearchParams({ path })
  return api<{ ok: boolean }>(`/api/library?${q}`, { method: "DELETE" })
}

export function skipTrack() {
  return api<{ ok: boolean }>("/api/control/skip", { method: "POST" })
}

export type PlaylistInfo = {
  slug: string
  name: string
  tracks: string[] | null
  track_count: number | null
  active: boolean
}

export type PlaylistsPayload = {
  active: string
  playlists: PlaylistInfo[]
}

export function getPlaylists() {
  return api<PlaylistsPayload>("/api/playlists")
}

export function savePlaylist(slug: string, name: string, tracks: string[] | null) {
  return api<PlaylistsPayload>(`/api/playlists/${encodeURIComponent(slug)}`, {
    method: "PUT",
    body: JSON.stringify({ name, tracks }),
  })
}

export function deletePlaylist(slug: string) {
  return api<PlaylistsPayload>(`/api/playlists/${encodeURIComponent(slug)}`, {
    method: "DELETE",
  })
}

export function activatePlaylist(playlist: string) {
  return api<PlaylistsPayload>("/api/playlists/activate", {
    method: "POST",
    body: JSON.stringify({ playlist }),
  })
}
