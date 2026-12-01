import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";
import solid from "@solidjs/vite-plugin";

const root = fileURLToPath(new URL(".", import.meta.url));

export default defineConfig({
  base: "/e-voice-kit/solid/",
  plugins: [solid()],
  server: {
    host: "0.0.0.0",
    port: 5173,
    strictPort: true,
    allowedHosts: ["projects.thefalcon.dev"]
  },
  resolve: {
    alias: {
      "@e-voice-kit/solid": resolve(root, "../../packages/javascript/solid/index.ts"),
      "@e-voice-kit/client": resolve(root, "../../packages/javascript/core/src/index.ts")
    }
  }
});
