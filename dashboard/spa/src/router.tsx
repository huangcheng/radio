import {
  Outlet,
  createRootRoute,
  createRoute,
  createRouter,
  redirect,
} from "@tanstack/react-router"

import { getMe } from "@/api"
import { ThemeProvider } from "@/components/theme"
import { AdminPage } from "@/pages/admin"
import { LibraryPage } from "@/pages/library"
import { ListenPage } from "@/pages/listen"
import { LoginPage } from "@/pages/login"
import { PlaylistsPage } from "@/pages/playlists"

const rootRoute = createRootRoute({
  component: () => (
    <ThemeProvider>
      <Outlet />
    </ThemeProvider>
  ),
})

const indexRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/",
  component: ListenPage,
})

const loginRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/login",
  component: LoginPage,
})

async function requireAuth() {
  try {
    await getMe()
  } catch {
    throw redirect({ to: "/login" })
  }
}

const adminRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/dashboard",
  component: AdminPage,
  beforeLoad: requireAuth,
})

const libraryRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/dashboard/library",
  component: LibraryPage,
  beforeLoad: requireAuth,
})

const playlistsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/dashboard/playlists",
  component: PlaylistsPage,
  beforeLoad: requireAuth,
})

const routeTree = rootRoute.addChildren([
  indexRoute,
  loginRoute,
  adminRoute,
  libraryRoute,
  playlistsRoute,
])

export const router = createRouter({ routeTree })

declare module "@tanstack/react-router" {
  interface Register {
    router: typeof router
  }
}
