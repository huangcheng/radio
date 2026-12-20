import { useState, type ComponentType, type ReactNode, type SVGProps } from "react"
import { Link, useRouterState } from "@tanstack/react-router"
import {
  FolderOpen,
  LayoutDashboard,
  ListMusic,
  LogOut,
  PanelLeft,
  Radio,
} from "lucide-react"

import { ThemeToggle } from "@/components/theme"
import { Button } from "@/components/ui/button"
import { cn } from "@/lib/utils"

type Icon = ComponentType<SVGProps<SVGSVGElement>>

const NAV: { to: string; label: string; icon: Icon; group: string; match?: "exact" | "prefix" }[] = [
  { to: "/dashboard", label: "Overview", icon: LayoutDashboard, group: "Station", match: "exact" },
  { to: "/dashboard/library", label: "Library", icon: FolderOpen, group: "Station", match: "prefix" },
  { to: "/dashboard/playlists", label: "Playlists", icon: ListMusic, group: "Station", match: "prefix" },
  { to: "/", label: "Listen", icon: Radio, group: "Public", match: "exact" },
]

const NAV_GROUPS = ["Station", "Public"] as const

function navActive(pathname: string, item: (typeof NAV)[number]) {
  if (item.match === "exact") return pathname === item.to
  return pathname === item.to || pathname.startsWith(item.to + "/")
}

export function AdminShell({
  title,
  description,
  username,
  onLogout,
  children,
}: {
  title: string
  description?: string
  username: string
  onLogout: () => void
  children: ReactNode
}) {
  const pathname = useRouterState({ select: (s) => s.location.pathname })
  const [mobileOpen, setMobileOpen] = useState(false)

  const sidebar = (
    <aside className="flex h-full w-64 flex-col border-r border-sidebar-border bg-sidebar text-sidebar-foreground">
      <div className="border-b border-sidebar-border px-5 py-6">
        <Link to="/dashboard" className="inline-flex items-center gap-2.5 font-medium" onClick={() => setMobileOpen(false)}>
          <Radio className="size-5 text-sidebar-primary" />
          <span>Radio</span>
          <span className="text-sidebar-foreground/55">console</span>
        </Link>
      </div>

      <nav className="flex-1 space-y-2 overflow-y-auto py-4">
        {NAV_GROUPS.map((group) => (
          <div key={group} className="px-3 py-1">
            <p className="mb-1 h-7 px-2 font-mono text-[9px] font-medium tracking-[0.13em] text-sidebar-foreground/55 uppercase">
              {group}
            </p>
            <ul className="flex flex-col gap-1">
              {NAV.filter((n) => n.group === group).map((n) => {
                const active = navActive(pathname, n)
                return (
                  <li key={n.to}>
                    <Link
                      to={n.to}
                      onClick={() => setMobileOpen(false)}
                      data-active={active}
                      className={cn(
                        "flex w-full items-center gap-2.5 overflow-hidden rounded-[10px] px-2.5 py-2 text-left text-[13px] text-sidebar-foreground/75 transition-[color,background-color] hover:bg-sidebar-accent hover:text-sidebar-accent-foreground",
                        active &&
                          "bg-sidebar-primary font-semibold text-sidebar-primary-foreground shadow-none hover:bg-sidebar-primary hover:text-sidebar-primary-foreground",
                      )}
                    >
                      <n.icon className="size-4 shrink-0" />
                      <span className="truncate">{n.label}</span>
                    </Link>
                  </li>
                )
              })}
            </ul>
          </div>
        ))}
      </nav>

      <div className="space-y-2 border-t border-sidebar-border p-4">
        <p className="truncate px-1 font-mono text-[11px] text-sidebar-foreground/55">{username}</p>
        <Button
          variant="ghost"
          size="sm"
          className="w-full justify-start text-sidebar-foreground/65 hover:bg-sidebar-accent hover:text-sidebar-foreground"
          onClick={onLogout}
        >
          <LogOut className="size-4" />
          Sign out
        </Button>
      </div>
    </aside>
  )

  return (
    <div className="flex min-h-svh bg-background">
      <div className="hidden md:block md:shrink-0">{sidebar}</div>

      {mobileOpen ? (
        <div className="fixed inset-0 z-40 md:hidden">
          <button
            type="button"
            className="absolute inset-0 bg-black/50"
            aria-label="Close menu"
            onClick={() => setMobileOpen(false)}
          />
          <div className="absolute inset-y-0 left-0 shadow-xl">{sidebar}</div>
        </div>
      ) : null}

      <div className="flex min-w-0 flex-1 flex-col">
        <header className="sticky top-0 z-20 flex min-h-14 shrink-0 items-center gap-3 border-b border-border/70 bg-background/95 px-4 py-2.5 backdrop-blur-md md:px-8">
          <Button
            variant="ghost"
            size="icon"
            className="md:hidden"
            aria-label="Open menu"
            onClick={() => setMobileOpen(true)}
          >
            <PanelLeft className="size-4" />
          </Button>
          <div className="flex min-w-0 flex-1 items-center gap-2 font-mono text-[10px] text-muted-foreground">
            <span>Radio</span>
            <span aria-hidden className="text-border">
              /
            </span>
            <strong className="truncate font-medium text-foreground">{title}</strong>
          </div>
          <ThemeToggle />
        </header>

        <div
          id="main-content"
          className="mx-auto flex w-full max-w-[90rem] min-w-0 flex-col gap-7 p-4 pb-12 md:p-8 md:pb-16"
        >
          <section className="flex flex-col gap-3 pt-1 pb-2" aria-labelledby="page-title">
            <div className="flex items-center gap-2.5 font-mono text-[9px] font-medium tracking-[0.13em] text-muted-foreground uppercase">
              <span className="h-0.5 w-5 bg-foreground" aria-hidden />
              Operator
            </div>
            <div>
              <h1
                id="page-title"
                className="max-w-[20ch] text-[clamp(2.25rem,3.4vw,3rem)] leading-[1.03] font-semibold tracking-[-0.057em] text-balance"
              >
                {title}
              </h1>
              {description ? (
                <p className="mt-3 max-w-[62ch] text-sm leading-6 text-muted-foreground">
                  {description}
                </p>
              ) : null}
            </div>
          </section>
          {children}
        </div>
      </div>
    </div>
  )
}
