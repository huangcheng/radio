import path from "path"
import { defineConfig } from "vite"
import react from "@vitejs/plugin-react"
import tailwindcss from "@tailwindcss/vite"

const proxyTarget = process.env.RADIO_DASHBOARD_PROXY || "http://127.0.0.1:8091"

export default defineConfig({
  plugins: [react(), tailwindcss()],
  resolve: {
    alias: {
      "@": path.resolve(__dirname, "./src"),
    },
  },
  server: {
    port: 3000,
    proxy: {
      "/api": proxyTarget,
      "/status": proxyTarget,
      "/healthz": proxyTarget,
      "/config": proxyTarget,
      "/metrics": proxyTarget,
      // Local only: Caddy owns /stream in production.
      "/stream": process.env.RADIO_STATION_PROXY || "http://127.0.0.1:8000",
    },
  },
})
