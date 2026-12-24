import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  root: "standalone",
  base: "./",
  // The 2 MB link preview picture in public/ only serves the hosted page.
  publicDir: false,
  plugins: [react()],
  build: {
    outDir: "../release/app",
    emptyOutDir: true,
    sourcemap: false,
  },
});
