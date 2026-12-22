// @ts-check
import { defineConfig } from 'astro/config';
import tailwindcss from '@tailwindcss/vite';

// The landing page at kix.run/. The docs are a separate Astro project
// (docs/, base /docs); .github/workflows/pages.yml merges the two builds.
export default defineConfig({
  site: 'https://kix.run',
  // Keep the space that a line break between inline elements makes. The
  // default removes it and joins words, such as "Star on GitHubInstall CLI".
  compressHTML: true,
  vite: {
    // Keep the prefixed CSS that Safari before 18 needs, such as
    // -webkit-backdrop-filter. Astro's default target removes it.
    build: { cssTarget: ['chrome111', 'edge111', 'firefox114', 'safari16.4', 'ios16.4'] },
    plugins: [tailwindcss()],
    server: { fs: { allow: ['..'] } },
  },
  devToolbar: { enabled: false },
});
