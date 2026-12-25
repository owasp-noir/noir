export function pageBase(defaultSize: number) {
  class Page {
    page = 0;
    limit = defaultSize;
    private hidden: string;
  }

  return Page;
}
