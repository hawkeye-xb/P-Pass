import { getCollection, type CollectionEntry } from 'astro:content';
import { guidePath, stripLangSuffix, type Lang } from './ui';

export async function getGuideStaticPaths(lang: Lang) {
  const visible = (data: { draft?: boolean }) =>
    import.meta.env.PROD ? data.draft !== true : true;
  const allGuides = await getCollection('guides', ({ data }) => visible(data));

  const alternatesBySlug = new Map<string, Partial<Record<Lang, string>>>();
  for (const entry of allGuides) {
    const slug = stripLangSuffix(entry.id);
    const map = alternatesBySlug.get(slug) ?? {};
    map[entry.data.lang] = guidePath(entry.data.lang, slug);
    alternatesBySlug.set(slug, map);
  }

  return allGuides
    .filter((entry) => entry.data.lang === lang)
    .map((guide: CollectionEntry<'guides'>) => {
      const slug = stripLangSuffix(guide.id);
      return {
        params: { slug },
        props: {
          guide,
          alternates: alternatesBySlug.get(slug),
        },
      };
    });
}
