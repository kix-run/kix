import { defineConfig } from 'astro/config';
import { unified } from '@astrojs/markdown-remark';
import starlight from '@astrojs/starlight';
import kixLlmsTxt from './src/lib/llms-txt.ts';
// Vendored locally. See src/lib/sidebar-topics/README-VENDOR.md.
import starlightSidebarTopics from './src/lib/sidebar-topics/index.ts';
import starlightLinksValidator from 'starlight-links-validator';
import starlightGitHubAlerts from 'starlight-github-alerts';
import starlightPageActions from 'starlight-page-actions';
import rehypeTableWrap from './src/lib/rehype-table-wrap.mjs';
import rehypeLinkTypes from './src/lib/rehype-link-types.mjs';
import remarkDocsBase from './src/lib/remark-docs-base.mjs';
import { existsSync, readFileSync } from 'node:fs';

const base = process.env.KIX_DOCS_BASE ?? '/docs';

// Return a docs path with the base in front, for redirect targets.
const under = (path) => `${base.replace(/\/$/, '')}${path}`;

// Return a redirect from each package page's old address, under
// /reference/package-catalog, to its address under /packages. The docs build
// generates catalog.json with the package pages (docs/scripts/package-catalog.py).
function packageRedirects() {
  const catalog = new URL('./src/content/docs/packages/catalog.json', import.meta.url);
  const packages = existsSync(catalog) ? JSON.parse(readFileSync(catalog, 'utf8')) : [];
  return Object.fromEntries([
    ['/reference/package-catalog', under('/packages/')],
    ...packages.map((p) => [`/reference/package-catalog/${p.id}`, under(`/${p.path}`)]),
  ]);
}

// https://astro.build/config
export default defineConfig({
  // Deployed under kix.run/docs/. CI builds the docs once per Kix version
  // and serves each build under its own path (docs/flake.nix,
  // .github/workflows/pages.yml): the latest release at /docs, main at
  // /docs/main, older minor releases at /docs/v<major>.<minor>.
  site: 'https://kix.run',
  base,
  // Pages that 0.10 renamed or folded into another page. Astro prefixes
  // the old path with `base` and leaves the new one as written.
  redirects: {
    '/reference/cli/deploy-apply': under('/reference/cli/deploy'),
    '/reference/cli/pf': under('/reference/cli/port-forward'),
    '/reference/cli/images': under('/reference/cli/list'),
    '/reference/cli/health': under('/reference/cli/status'),
    '/reference/cli/drift': under('/reference/cli/status'),
    '/how-to/operate-a-cluster/preview-changes-with-kix-diff': under('/how-to/operate-a-cluster/preview-changes-with-kix-plan'),
    '/how-to/operate-a-cluster/use-kix-pf': under('/how-to/operate-a-cluster/use-kix-port-forward'),
    '/how-to/policy-ci-and-compliance/generate-pr-review-markdown-from-kix-diff': under('/how-to/policy-ci-and-compliance/generate-pr-review-markdown-from-kix-plan'),
    ...packageRedirects(),
  },
  // Keep the space that a line break between inline elements makes. The
  // default removes it and joins words.
  compressHTML: true,
  // Write scoped styles as `:where(.astro-…)`, so that kix.css can override
  // a component's style with a plain class selector.
  scopedStyleStrategy: 'where',
  vite: {
    // Keep the prefixed CSS that Safari before 18 needs, such as
    // -webkit-backdrop-filter. Astro's default target removes it.
    build: { cssTarget: ['chrome111', 'edge111', 'firefox114', 'safari16.4', 'ios16.4'] },
  },
  markdown: {
    // The three plugins are remark and rehype plugins, which Astro's default
    // processor does not run.
    processor: unified({
      remarkPlugins: [[remarkDocsBase, { base }]],
      rehypePlugins: [rehypeTableWrap, [rehypeLinkTypes, { base }]],
    }),
  },
  integrations: [
    starlight({
      title: 'Kix',
      description:
        'Kix is a Kubernetes compiler. Compile your whole cluster from one definition. If it compiles, it will deploy safely.',
      head: [
        { tag: 'meta', attrs: { property: 'og:image', content: 'https://kix.run/og-image@2x.png' } },
        { tag: 'meta', attrs: { property: 'og:image:width', content: '2400' } },
        { tag: 'meta', attrs: { property: 'og:image:height', content: '1260' } },
        { tag: 'meta', attrs: { property: 'og:image:alt', content: 'Kix is a Kubernetes compiler.' } },
        { tag: 'meta', attrs: { name: 'twitter:image', content: 'https://kix.run/og-image@2x.png' } },
        { tag: 'meta', attrs: { name: 'twitter:image:alt', content: 'Kix is a Kubernetes compiler.' } },
      ],
      // Kix theme: tokens, content, and chrome styles. The design source is
      // the kix-oss-handoff folder (frames mJBvI, o1hudj, z240z).
      customCss: [
        '@fontsource-variable/inter-tight',
        '@fontsource-variable/jetbrains-mono',
        './src/styles/kix.css',
      ],
      lastUpdated: true,
      components: {
        // Adds <link rel="alternate" type="text/markdown"> pointing at
        // the page's `.md` twin, which is how Codex CLI discovers it.
        Head: './src/components/Head.astro',
        // Two-row header: logo, search, version, GitHub, theme, and the
        // install link, then the Diátaxis topic tabs.
        Header: './src/components/Header.astro',
        // Used by Starlight's mobile menu footer: the version picker and
        // the theme toggle.
        ThemeSelect: './src/components/ThemeSelect.astro',
        // Logo mark, "kix", and "/docs".
        SiteTitle: './src/components/SiteTitle.astro',
        // Eyebrow, title, lead, and the notice on docs that are not the
        // latest release. Displaces starlight-page-actions (its copy
        // button moves to PageSidebar).
        PageTitle: './src/components/PageTitle.astro',
        // "On this page" plus the Copy as Markdown action.
        PageSidebar: './src/components/PageSidebar.astro',
        // Grid of the article column and the right rail.
        TwoColumnContent: './src/components/TwoColumnContent.astro',
        // Topic heading, numbered tutorial lessons, and grouped how-to and
        // reference sections. Takes precedence over the vendored
        // starlight-sidebar-topics Sidebar override.
        Sidebar: './src/components/Sidebar.astro',
        Pagination: './src/components/Pagination.astro',
        Footer: './src/components/Footer.astro',
      },
      plugins: [
        // Splits the sidebar into Diátaxis "topics" so only the
        // current topic's children show in the left nav. The topics
        // render as tabs in src/components/Header.astro on wide screens
        // and at the top of the sidebar in the mobile menu.
        // See https://starlight-sidebar-topics.netlify.app/
        //
        // The second arg maps URL patterns to topic ids so that pages
        // not enumerated in `items` (e.g. each quadrant's index.mdx,
        // versioned snapshots under `v0.1/`) still resolve to a topic.
        starlightSidebarTopics(
          [
            {
              id: 'home',
              label: 'Start',
              link: '/',
              icon: 'star',
              items: [
                { label: 'Welcome', link: '/' },
              ],
            },
            {
              id: 'concepts',
              label: 'Concepts',
              link: '/concepts/',
              icon: 'puzzle',
              items: [
                {
                  label: 'Core model',
                  items: [
                    'concepts/overview',
                    'concepts/packages-and-clusters',
                    'concepts/the-dependency-graph',
                    'concepts/dependency-contracts',
                    'concepts/dependency-injection',
                  ],
                },
                {
                  label: 'Policy, networking, and operations',
                  items: [
                    'concepts/availability-levels',
                    'concepts/network-policy',
                    'concepts/scorecard-levels',
                    'concepts/helm-integration',
                    'concepts/server-side-apply-and-drift',
                    'concepts/shared-clusters',
                  ],
                },
              ],
            },
            {
              id: 'tutorials',
              label: 'Tutorials',
              link: '/tutorials/',
              icon: 'open-book',
              items: [
                { autogenerate: { directory: 'tutorials' } },
              ],
            },
            {
              id: 'how-to',
              label: 'How-to guides',
              link: '/how-to/',
              icon: 'rocket',
              items: [
                { label: 'Start and inspect a Kix project', items: [{ autogenerate: { directory: 'how-to/start-and-inspect' } }] },
                { label: 'Operate a cluster', items: [{ autogenerate: { directory: 'how-to/operate-a-cluster' } }] },
                { label: 'Promote images', items: [{ autogenerate: { directory: 'how-to/promote-images' } }] },
                { label: 'Debug dependency wiring', items: [{ autogenerate: { directory: 'how-to/debug-dependency-wiring' } }] },
                { label: 'Author packages and clusters', items: [{ autogenerate: { directory: 'how-to/author-packages-and-clusters' } }] },
                { label: 'Adopt existing resources', items: [{ autogenerate: { directory: 'how-to/adopt-existing-resources' } }] },
                { label: 'Platform capabilities', items: [{ autogenerate: { directory: 'how-to/platform-capabilities' } }] },
                { label: 'Policy, CI, and compliance', items: [{ autogenerate: { directory: 'how-to/policy-ci-and-compliance' } }] },
                { label: 'Package task guides', items: [{ autogenerate: { directory: 'how-to/package-task-guides' } }] },
              ],
            },
            {
              id: 'reference',
              label: 'Reference',
              link: '/reference/',
              icon: 'information',
              items: [
                {
                  label: 'Clusters and instances',
                  items: [
                    'reference/kix-toml',
                    'reference/cluster-configuration',
                    'reference/instances-and-composition',
                    'reference/flavors-and-capabilities',
                  ],
                },
                {
                  label: 'Package authoring',
                  items: [
                    'reference/package-anatomy',
                    'reference/resources-and-out',
                    'reference/composition-helpers',
                    'reference/secrets-crds-and-rbac',
                    'reference/helm-and-imports',
                  ],
                },
                {
                  label: 'Policy and runtime contracts',
                  items: [
                    'reference/dependency-contracts',
                    'reference/scorecard-and-rules',
                    'reference/validation-checks',
                    'reference/annotations-crds-and-receipts',
                  ],
                },
                { label: 'CLI', items: [{ autogenerate: { directory: 'reference/cli' } }] },
              ],
            },
            {
              id: 'packages',
              label: 'Packages',
              link: '/packages/',
              icon: 'seti:folder',
              // One link for the catalog and its package pages. Sidebar.astro
              // marks it while a package page is open.
              items: [{ label: 'Package catalog', link: '/packages/' }],
            },
          ],
          {
            topics: {
              concepts: ['/concepts', '/concepts/**', '/*/concepts', '/*/concepts/**'],
              tutorials: ['/tutorials', '/tutorials/**', '/*/tutorials', '/*/tutorials/**'],
              'how-to': ['/how-to', '/how-to/**', '/*/how-to', '/*/how-to/**'],
              reference: ['/reference', '/reference/**', '/*/reference', '/*/reference/**'],
              packages: ['/packages', '/packages/**', '/*/packages', '/*/packages/**'],
            },
          },
        ),
        kixLlmsTxt(),
        // Fails the build on broken internal links, catching rot in the
        // dense Diátaxis cross-link graph.
        starlightLinksValidator(),
        // Renders GitHub-style `> [!NOTE]` / `> [!WARNING]` blocks as
        // Starlight asides (handy when copying from issues/READMEs).
        starlightGitHubAlerts(),
        // Generates the `.md` twins behind "Copy as Markdown". The button
        // itself is rendered by src/components/PageSidebar.astro because
        // our PageTitle override displaces the plugin's.
        starlightPageActions({ actions: { chatgpt: false, claude: false, markdown: true } }),
      ],
    }),
  ],
});
