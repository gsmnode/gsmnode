import { ref, computed } from "vue";

const PER_PAGE = 50;

// State for a list the server hands out a page at a time.
//
// `fetchPage(query)` gets "page=N&per_page=M" to append to its own filters and
// resolves to the response's { items, total }, prepared for display.
//
// A load that has been overtaken by a newer one is dropped: decrypting a page
// takes seconds, so an unfiltered list can easily finish after the filtered one
// the user has since asked for.
export function usePagedList(fetchPage) {
  const items = ref([]);
  const loading = ref(true);
  const loadingMore = ref(false);
  const error = ref("");
  const page = ref(0);
  const total = ref(0);
  const hasMore = computed(() => page.value * PER_PAGE < total.value);
  let run = 0;

  const get = (n) => fetchPage(`page=${n}&per_page=${PER_PAGE}`);

  // Fetches the list from the top, keeping the current rows up until it arrives.
  async function load() {
    const mine = ++run;
    loading.value = true;
    loadingMore.value = false;
    error.value = "";
    try {
      const res = await get(1);
      if (mine !== run) return;
      items.value = res.items;
      total.value = res.total;
      page.value = 1;
    } catch (e) {
      if (mine === run) error.value = e.message;
    } finally {
      if (mine === run) loading.value = false;
    }
  }

  // For a changed filter: the rows on screen no longer belong to it, so they go
  // even if the load then fails.
  function restart() {
    items.value = [];
    page.value = total.value = 0;
    return load();
  }

  async function loadMore() {
    if (loading.value || loadingMore.value) return;
    const mine = run;
    loadingMore.value = true;
    error.value = "";
    try {
      const res = await get(page.value + 1);
      if (mine !== run) return;
      // Anything that arrived since the first page pushed rows down into this one.
      const seen = new Set(items.value.map((i) => i.id));
      items.value = [...items.value, ...res.items.filter((i) => !seen.has(i.id))];
      total.value = res.total;
      page.value++;
    } catch (e) {
      if (mine === run) error.value = e.message;
    } finally {
      if (mine === run) loadingMore.value = false;
    }
  }

  return { items, loading, loadingMore, error, hasMore, load, restart, loadMore };
}
