import { svelte } from '@sveltejs/vite-plugin-svelte';
import path from 'path';
import { defineConfig } from 'vitest/config';

export default defineConfig({
  // Lets tests mount real components; Svelte files are otherwise not transformed here
  plugins: [svelte({ hot: false })],
  test: {
    environment: 'jsdom',
    // Node.js 25+ defines its own localStorage global, which hides jsdom's.
    execArgv: ['--no-experimental-webstorage'],
    // setupFiles: ['./../../setup.ts'],
    setupFiles: ['./src/tests/setup.ts'],
    globals: true,
    include: ['./**/*.{test,spec}.{js,ts}'],
  },
  resolve: {
    // Mounted components need Svelte's client runtime, not its SSR build
    conditions: ['browser'],
    alias: {
      $components: path.resolve(__dirname, './src/components'),
      $stores: path.resolve(__dirname, './src/stores'),
      $config: path.resolve(__dirname, './src/app.config.ts'),
      $libs: path.resolve(__dirname, './src/libs'),
      $nftAPI: path.resolve(__dirname, './src/libs/nft'),
      $abi: path.resolve(__dirname, './src/abi/index.ts'),
      $bridgeConfig: path.resolve(__dirname, './__mocks__/$bridgeConfig.ts'),
      $chainConfig: path.resolve(__dirname, './src/generated/chainConfig.ts'),
      $relayerConfig: path.resolve(__dirname, './src/generated/relayerConfig.ts'),
      $customToken: path.resolve(__dirname, './__mocks__/$customToken.ts'),
      $mocks: path.resolve(__dirname, './src/tests/mocks/index.ts'),
      '$env/static/public': path.resolve(__dirname, './__mocks__/$env/static/public.ts'),
      '$env/dynamic/public': path.resolve(__dirname, './__mocks__/$env/dynamic/public.ts'),
      '$env/static/private': path.resolve(__dirname, './__mocks__/$env/static/private.ts'),
    },
  },
});
