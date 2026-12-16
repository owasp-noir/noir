import { routeAction$ } from "@builder.io/qwik-city";

export const usePublish = routeAction$<{ published: boolean }>(async () => ({ published: true }));
