// Lint baseline (P0 inverted-pyramid checklist): bug-catching rules only.
// No style/format rules. True-bug rules stay error, never downgraded;
// only no-unused-vars stock may warn, with reasons in the P0 report.
import tseslint from 'typescript-eslint';
import globals from 'globals';

const bugRules = {
  'no-dupe-keys': 'error',
  'no-dupe-args': 'error',
  'no-duplicate-case': 'error',
  'no-unreachable': 'error',
  'no-fallthrough': 'error',
  'no-const-assign': 'error',
  'no-redeclare': 'error',
  'use-isnan': 'error',
  'valid-typeof': 'error',
  'no-self-assign': 'error',
  'no-self-compare': 'error',
  'no-unsafe-negation': 'error',
  'no-cond-assign': 'error',
  'no-constant-condition': ['error', { checkLoops: false }],
};
const unusedWarn = ['warn', { args: 'none', varsIgnorePattern: '^_' }];

export default [
  {
    ignores: [
      'node_modules/**', '**/node_modules/**', '**/dist/**',
      'apps/menubar/build/**', 'spikes/**', 'p0/**',
    ],
  },
  {
    // Node-side TypeScript: bridge, crypto, protocol. no-undef off (tsc covers).
    files: ['apps/bridge/src/**/*.ts', 'packages/**/*.ts'],
    languageOptions: { parser: tseslint.parser, globals: { ...globals.node } },
    rules: { ...bugRules, 'no-undef': 'off', 'no-unused-vars': unusedWarn },
  },
  {
    // Relay Worker TypeScript.
    files: ['apps/relay/src/**/*.ts'],
    languageOptions: { parser: tseslint.parser, globals: { ...globals.worker } },
    rules: { ...bugRules, 'no-undef': 'off', 'no-unused-vars': unusedWarn },
  },
  {
    // Web client TypeScript (browser).
    files: ['apps/web/src/**/*.ts', 'apps/web/*.ts'],
    languageOptions: { parser: tseslint.parser, globals: { ...globals.browser } },
    rules: { ...bugRules, 'no-undef': 'off', 'no-unused-vars': unusedWarn },
  },
  {
    // Plain JS/MJS: bridge tests, mcp server, scripts.
    files: ['apps/bridge/test/**/*.mjs', 'apps/mcp/**/*.mjs', 'packages/*/scripts/**/*.mjs', 'apps/web/scripts/**/*.mjs', 'scripts/**/*.mjs', '*.mjs'],
    languageOptions: { globals: { ...globals.node } },
    rules: { ...bugRules, 'no-undef': 'error', 'no-unused-vars': unusedWarn },
  },
];
