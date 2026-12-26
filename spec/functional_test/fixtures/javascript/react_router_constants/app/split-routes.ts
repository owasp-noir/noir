import { type RouteConfigEntry, prefix, route } from "@react-router/dev/routes";
export const splitRoutes = [route("split-kid", "./pages/split-kid.tsx")];
export const withLocale = (routes: RouteConfigEntry[]) => prefix(":lang", routes);
