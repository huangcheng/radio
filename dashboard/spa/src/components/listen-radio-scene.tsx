import { useEffect, useRef, type MutableRefObject } from "react"
import * as THREE from "three"

export type ListenSceneSignals = {
  playing: boolean
  energy: number
  /** Optional 32-bin spectrum 0..1 for the mesh. */
  bins: Float32Array
}

type Props = {
  signals: MutableRefObject<ListenSceneSignals>
  className?: string
}

function cssVar(name: string, fallback: string) {
  const v = getComputedStyle(document.documentElement).getPropertyValue(name).trim()
  return v || fallback
}

function cssColor(css: string, fallback: number) {
  const el = document.createElement("div")
  el.style.color = css
  document.body.appendChild(el)
  const rgb = getComputedStyle(el).color
  document.body.removeChild(el)
  const m = rgb.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)/)
  if (!m) return new THREE.Color(fallback)
  return new THREE.Color(`rgb(${m[1]}, ${m[2]}, ${m[3]})`)
}

/**
 * Quiet RF instrument: a lit spectrum plane over a fine grid.
 * Reads `signals` every frame — no React re-renders.
 */
export function ListenRadioScene({ signals, className }: Props) {
  const hostRef = useRef<HTMLDivElement | null>(null)

  useEffect(() => {
    const host = hostRef.current
    if (!host) return

    const readTheme = () => {
      const bg = cssColor(cssVar("--background", "#1a1c24"), 0x1a1c24)
      const primary = cssColor(cssVar("--primary", "#c8f000"), 0xc8f000)
      const fg = cssColor(cssVar("--foreground", "#ececf2"), 0xececf2)
      const muted = cssColor(cssVar("--muted-foreground", "#8b8b9a"), 0x8b8b9a)
      const dark = document.documentElement.classList.contains("dark")
      return { bg, primary, fg, muted, dark }
    }

    let theme = readTheme()

    const scene = new THREE.Scene()
    scene.background = null
    scene.fog = new THREE.Fog(theme.bg.getHex(), 6, 18)

    const camera = new THREE.PerspectiveCamera(32, 1, 0.1, 40)
    camera.position.set(0, 3.6, 7.2)
    camera.lookAt(0, 0.2, -1.2)

    const renderer = new THREE.WebGLRenderer({ antialias: true, alpha: true })
    renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2))
    renderer.setClearColor(0x000000, 0)
    renderer.toneMapping = THREE.ACESFilmicToneMapping
    renderer.toneMappingExposure = theme.dark ? 1.0 : 0.88
    host.appendChild(renderer.domElement)

    const ambient = new THREE.AmbientLight(0xffffff, theme.dark ? 0.25 : 0.45)
    scene.add(ambient)
    const key = new THREE.DirectionalLight(0xffffff, theme.dark ? 0.7 : 0.55)
    key.position.set(2, 8, 4)
    scene.add(key)
    const accent = new THREE.DirectionalLight(theme.primary.getHex(), 0.45)
    accent.position.set(-4, 3, -2)
    scene.add(accent)

    // Fine reference grid (instrument floor)
    const grid = new THREE.GridHelper(16, 32, theme.muted.getHex(), theme.muted.getHex())
    grid.position.y = 0
    const gridMats = grid.material as THREE.LineBasicMaterial | THREE.LineBasicMaterial[]
    const paintGrid = (opacity: number) => {
      const mats = Array.isArray(gridMats) ? gridMats : [gridMats]
      for (const m of mats) {
        m.transparent = true
        m.opacity = opacity
        m.color.copy(theme.muted)
      }
    }
    paintGrid(theme.dark ? 0.14 : 0.18)
    scene.add(grid)

    // Spectrum surface
    const SEG_X = 64
    const SEG_Z = 48
    const geo = new THREE.PlaneGeometry(14, 10, SEG_X, SEG_Z)
    geo.rotateX(-Math.PI / 2)
    const pos = geo.attributes.position as THREE.BufferAttribute
    const baseY = new Float32Array(pos.count)
    for (let i = 0; i < pos.count; i++) baseY[i] = pos.getY(i)

    const surfMat = new THREE.MeshBasicMaterial({
      color: theme.primary,
      wireframe: true,
      transparent: true,
      opacity: theme.dark ? 0.78 : 0.55,
    })
    const surface = new THREE.Mesh(geo, surfMat)
    surface.position.z = -1.2
    scene.add(surface)

    // Soft under-glow plane (solid, very quiet)
    const glowMat = new THREE.MeshBasicMaterial({
      color: theme.primary,
      transparent: true,
      opacity: theme.dark ? 0.07 : 0.1,
      depthWrite: false,
    })
    const glow = new THREE.Mesh(new THREE.PlaneGeometry(14, 10), glowMat)
    glow.rotation.x = -Math.PI / 2
    glow.position.set(0, 0.02, -1.2)
    scene.add(glow)

    const resize = () => {
      const w = host.clientWidth || 1
      const h = host.clientHeight || 1
      camera.aspect = w / h
      camera.updateProjectionMatrix()
      renderer.setSize(w, h, false)
    }
    resize()
    const ro = new ResizeObserver(resize)
    ro.observe(host)

    const applyTheme = () => {
      theme = readTheme()
      if (scene.fog instanceof THREE.Fog) {
        scene.fog.color.copy(theme.bg)
      }
      renderer.toneMappingExposure = theme.dark ? 1.0 : 0.88
      ambient.intensity = theme.dark ? 0.25 : 0.45
      key.intensity = theme.dark ? 0.7 : 0.55
      accent.color.copy(theme.primary)
      surfMat.color.copy(theme.primary)
      surfMat.opacity = theme.dark ? 0.78 : 0.55
      glowMat.color.copy(theme.primary)
      glowMat.opacity = theme.dark ? 0.07 : 0.1
      paintGrid(theme.dark ? 0.14 : 0.2)
    }

    let raf = 0
    const t0 = performance.now()

    const tick = (now: number) => {
      raf = requestAnimationFrame(tick)
      const t = (now - t0) / 1000
      const { playing, energy, bins } = signals.current
      const e = playing ? Math.min(1, Math.max(0, energy)) : 0

      for (let i = 0; i < pos.count; i++) {
        const x = pos.getX(i)
        const z = pos.getZ(i)
        // Map x into spectrum bins
        const u = (x + 7) / 14
        const binIndex = Math.min(bins.length - 1, Math.max(0, Math.floor(u * bins.length)))
        const neighbor = Math.min(bins.length - 1, binIndex + 1)
        const frac = u * bins.length - binIndex
        const spectrum = bins.length
          ? bins[binIndex] * (1 - frac) + bins[neighbor] * frac
          : 0

        const idle =
          Math.sin(x * 0.5 + t * 1.05) * 0.22 +
          Math.sin(z * 0.65 - t * 0.9) * 0.14 +
          Math.sin((x + z) * 0.32 + t * 0.45) * 0.1

        const live =
          spectrum * 1.6 * (0.6 + e) +
          Math.sin(x * 1.15 - t * 3.0) * 0.16 * e +
          Math.sin(z * 0.85 + t * 2.0) * 0.1 * e

        // Stronger toward the camera so the field fills the lower stage
        const depth = THREE.MathUtils.clamp((-z + 2.5) / 8, 0, 1)
        const y = (playing ? live : idle) * (0.45 + depth * 0.7)
        pos.setY(i, baseY[i] + y)
      }
      pos.needsUpdate = true

      const baseOpacity = theme.dark ? 0.72 : 0.5
      surfMat.opacity = baseOpacity + e * 0.22
      glowMat.opacity = (theme.dark ? 0.05 : 0.08) + e * 0.1

      // Slow instrument drift
      camera.position.x = Math.sin(t * 0.07) * 0.35
      camera.position.y = 3.35 + Math.sin(t * 0.11) * 0.08
      camera.lookAt(0, 0.35 + e * 0.25, -1.0)

      renderer.render(scene, camera)
    }
    raf = requestAnimationFrame(tick)

    const mo = new MutationObserver(applyTheme)
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] })

    return () => {
      cancelAnimationFrame(raf)
      ro.disconnect()
      mo.disconnect()
      renderer.dispose()
      if (renderer.domElement.parentNode === host) host.removeChild(renderer.domElement)
      scene.traverse((obj) => {
        if (obj instanceof THREE.Mesh || obj instanceof THREE.LineSegments) {
          const g = (obj as THREE.Mesh).geometry
          g?.dispose()
          const mat = (obj as THREE.Mesh).material
          const mats = Array.isArray(mat) ? mat : mat ? [mat] : []
          for (const m of mats) m.dispose()
        }
      })
    }
  }, [signals])

  return <div ref={hostRef} className={className} aria-hidden />
}
