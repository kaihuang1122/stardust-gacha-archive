import { defineConfig, globalIgnores } from "eslint/config";
import nextVitals from "eslint-config-next/core-web-vitals";
import nextTs from "eslint-config-next/typescript";

const eslintConfig = defineConfig([
  ...nextVitals,
  ...nextTs,
  {
    rules: {
      // These addresses belong to the local service, which answers with a file.
      "@next/next/no-location-assign-relative-destination": "off",
      // So do the pictures. There is no server that could resize them.
      "@next/next/no-img-element": "off",
    },
  },
  // Override default ignores of eslint-config-next.
  globalIgnores([
    // Default ignores of eslint-config-next:
    ".next/**",
    "out/**",
    "build/**",
    "next-env.d.ts",
    // Built files:
    "release/**",
    "desktop/bin/**",
    "work/**",
  ]),
]);

export default eslintConfig;
