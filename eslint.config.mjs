import js from "@eslint/js";
import globals from "globals";
import { defineConfig } from "eslint/config";
import pluginESx from "eslint-plugin-es-x";
import compat from "eslint-plugin-compat";

export default defineConfig([
  js.configs.recommended,

  // Disallows every syntax feature newer than ES5
  pluginESx.configs["restrict-to-es5"],

  // Web API targets from browserslist
  compat.configs["flat/recommended"],

  {
    files: ["assets/js/**"],
    languageOptions: {
      ecmaVersion: "latest", // parser stays modern -> readable diagnostics
      sourceType: "script", // REQUIRED for /* exported */
      globals: { ...globals.browser },
    },
    rules: {
      "no-unused-vars": ["warn", { vars: "local" }],
      "no-undef": "error",
    },
  },

  {
    ignores: [
      "assets/js/videojs-youtube-annotations.min.js",
      "assets/js/silvermine-videojs-quality-selector.min.js",
      "assets/videojs/**",
      "eslint.config.mjs",
    ],
  },
]);
