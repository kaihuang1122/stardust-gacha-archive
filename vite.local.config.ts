import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  root: "standalone",
  base: "./",
  publicDir: "../public",
  plugins: [react()],
  build: {
    outDir: "../release/app",
    emptyOutDir: true,
    sourcemap: false,
  },
});
