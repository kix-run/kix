// Marks the sidebar link a page sits under when the page has no link of its
// own. The package pages are the case: the sidebar lists only "Package
// catalog", which stays marked while any package page is open.
import type { StarlightRouteData } from '@astrojs/starlight/route-data';

type SidebarEntry = StarlightRouteData['sidebar'][number];
type SidebarLink = Extract<SidebarEntry, { type: 'link' }>;

const withSlash = (path: string): string => (path.endsWith('/') ? path : `${path}/`);

function links(entries: SidebarEntry[]): SidebarLink[] {
  return entries.flatMap((entry) => (entry.type === 'link' ? [entry] : links(entry.entries)));
}

// Return whether `markCurrentAncestor` marked this link.
export function isCurrentAncestor(entry: SidebarLink): boolean {
  return entry.attrs?.['aria-current'] === 'true';
}

// Return the sidebar with `aria-current="true"` on the link whose path most
// closely contains `pathname`. A sidebar that already links the page comes
// back unchanged.
export function markCurrentAncestor(entries: SidebarEntry[], pathname: string): SidebarEntry[] {
  const all = links(entries);
  if (all.some((link) => link.isCurrent)) return entries;
  const page = withSlash(pathname);
  const ancestor = all
    .filter((link) => page.startsWith(withSlash(link.href)))
    .sort((a, b) => b.href.length - a.href.length)[0];
  if (!ancestor) return entries;
  const mark = (list: SidebarEntry[]): SidebarEntry[] =>
    list.map((entry) =>
      entry.type === 'link'
        ? entry === ancestor
          ? { ...entry, attrs: { ...entry.attrs, 'aria-current': 'true' } }
          : entry
        : { ...entry, entries: mark(entry.entries) },
    );
  return mark(entries);
}
