/** @type {import('tailwindcss').Config} */
export default {
  content: ["./index.html", "./src/**/*.{js,ts,jsx,tsx}"],
  theme: {
    extend: {
      colors: {
        cobalt: {
          50: "#EEF4FF",
          100: "#DCE8FF",
          200: "#BFD4FF",
          300: "#93B8FF",
          400: "#5C91FF",
          500: "#266BFF",
          600: "#0052FF",
          700: "#003ECC",
          800: "#0632A1",
          900: "#0A2368",
          950: "#081433"
        }
      },
      fontFamily: {
        sans: [
          "Inter",
          "SF Pro Display",
          "Segoe UI Variable",
          "system-ui",
          "-apple-system",
          "sans-serif"
        ],
        mono: ["JetBrains Mono", "ui-monospace", "SFMono-Regular", "monospace"]
      },
      boxShadow: {
        card: "0 1px 2px rgba(15, 23, 42, 0.04), 0 10px 28px -12px rgba(15, 23, 42, 0.08)",
        "card-hover":
          "0 2px 6px rgba(0, 82, 255, 0.06), 0 18px 36px -14px rgba(0, 82, 255, 0.14)"
      }
    }
  },
  plugins: []
};
