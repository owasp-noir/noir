import { routeAction$ } from "@builder.io/qwik-city";

export const useSave: ReturnType<typeof routeAction$> = routeAction$(async () => ({ saved: true }));
