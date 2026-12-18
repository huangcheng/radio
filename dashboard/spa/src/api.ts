export type Track = { file: string; title: string }

/** Public /status — no library / now-playing leakage. */
export type StatusPayload = {
  station: string
  stream_url: string
  listeners: Record<string, number>
}

/** Authenticated /api/status/full. */
export type FullStatusPayload = StatusPayload & {
  now_playing: Track | null
  current_index: number | null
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
  | { tracks: LibraryTrack[]; count: number }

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
