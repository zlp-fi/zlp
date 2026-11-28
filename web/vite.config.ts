import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Pure-static relative bundle (`base: './'`) ready for IPFS + ENS (`*.eth.limo`)
export default defineConfig({
  base: "./",
  plugins: [react()],
  build: {
    target: "es2022",
    outDir: "dist",
    sourcemap: false
  }
});
