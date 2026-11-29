// Detects which docs pages embed a <Video> or <video> player (outside fenced
// code blocks) so Sidebar.astro can render a subtle video indicator beside
// those links without manual frontmatter or sidebar config.
import { getCollection } from 'astro:content';
import type { StarlightRouteData } from '@astrojs/starlight/route-data';

type SidebarEntry = StarlightRouteData['sidebar'][number];

const FENCED_CODE = /```[\s\S]*?```/g;
const VIDEO_TAG = /<(?:Video|video)\b/;

export const trimTrailingSlash = (path: string): string => path.replace(/\/+$/, '') || '/';

function normalizeDocId(rawId: string): string {
  return rawId.replace(/\.(mdx|md)$/u, '').replace(/(?:^|\/)index$/u, '');
}

let cachedBase: string | undefined;
let cachedPaths: Promise<Set<string>> | undefined;

export function getVideoPagePaths(baseUrl: string): Promise<Set<string>> {
  const base = baseUrl.replace(/\/+$/, '');
  if (!import.meta.env.DEV && cachedPaths && cachedBase === base) {
    return cachedPaths;
  }
  cachedBase = base;
  cachedPaths = getCollection('docs').then((entries) => {
    const paths = new Set<string>();
    for (const entry of entries) {
      const stripped = (entry.body ?? '').replace(FENCED_CODE, '');
      if (!VIDEO_TAG.test(stripped)) continue;
      const slug = normalizeDocId(entry.id);
      paths.add(slug ? `${base}/${slug}` : base || '/');
    }
    return paths;
  });
  return cachedPaths;
}

export function markSidebarVideos(
  entries: SidebarEntry[],
  videoPaths: ReadonlySet<string>,
): SidebarEntry[] {
  return entries.map((entry) => {
    if (entry.type === 'link') {
      if (!videoPaths.has(trimTrailingSlash(entry.href))) return entry;
      return {
        ...entry,
        attrs: { ...entry.attrs, 'data-has-video': '' },
      };
    }
    return {
      ...entry,
      entries: markSidebarVideos(entry.entries, videoPaths),
    };
  });
}
