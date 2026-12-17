import type { ReactNode } from "react"
import { Radio } from "lucide-react"

import { ThemeToggle } from "@/components/theme"

export function AuthShell({
  children,
  footer,
  title,
}: {
  children: ReactNode
  footer?: ReactNode
  title: string
}) {
  return (
    <div className="grid min-h-svh grid-rows-[auto_1fr] bg-background lg:grid-cols-[minmax(380px,0.9fr)_minmax(0,1.1fr)] lg:grid-rows-none">
      <section
        aria-label="Radio"
        className="relative flex flex-col overflow-hidden border-b border-sidebar-border bg-sidebar px-6 py-7 text-sidebar-foreground sm:px-10 lg:min-h-svh lg:border-r lg:border-b-0 lg:px-12 lg:py-10"
      >
        <div className="pointer-events-none absolute inset-0 opacity-40" aria-hidden>
          <div className="absolute top-0 bottom-0 left-[72%] w-px bg-sidebar-border/50" />
          <div className="absolute right-0 bottom-[28%] left-0 h-px bg-sidebar-border/50" />
        </div>
        <div className="relative z-10 flex items-center gap-2.5 font-medium">
          <Radio className="size-5 text-primary" />
          <span>Radio</span>
          <span className="text-sidebar-foreground/55">· internet radio console</span>
        </div>
        <p className="relative z-10 mt-5 text-[15px] leading-6 font-medium tracking-[-0.02em] text-sidebar-foreground/80 lg:hidden">
          One playlist. Live streams.
        </p>
        <div className="relative z-10 my-auto hidden py-8 lg:block lg:py-16" aria-hidden>
          <p className="mb-5 font-mono text-[9px] tracking-[0.14em] text-primary uppercase">
            DNAS-compatible ICY
          </p>
          <p className="text-[clamp(2.75rem,5vw,4.5rem)] leading-[0.98] font-medium tracking-[-0.062em]">
            One playlist.
            <br />
            Live streams.
          </p>
          <p className="mt-6 max-w-[38ch] text-[13px] leading-6 text-sidebar-foreground/70">
            Operator sign-in for library and station controls. Listening stays public on the
            homepage.
          </p>
        </div>
        <p className="relative z-10 hidden font-mono text-[10px] tracking-[0.12em] text-sidebar-foreground/70 uppercase lg:block">
          MP3 · AAC · FLAC · WAV
        </p>
      </section>

      <main className="relative flex flex-col items-center justify-center px-5 py-10 sm:px-8 lg:min-h-svh lg:px-12 lg:py-14">
        <h1 className="sr-only">{title}</h1>
        <div className="w-full max-w-sm">{children}</div>
        <div className="mt-7 flex max-w-sm items-center justify-center gap-2 text-center text-xs leading-5 text-muted-foreground">
          {footer}
          <ThemeToggle />
        </div>
      </main>
    </div>
  )
}
