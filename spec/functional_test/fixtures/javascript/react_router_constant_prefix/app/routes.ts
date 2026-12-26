import { type RouteConfig, prefix, route } from "@react-router/dev/routes";

const PRESS = "press";
const pressRoutes = [route("kit", "./kit.tsx")];
const newsRoutes = [route("news", "./news.tsx")];
const localized = (PRESS: string) => prefix(PRESS, newsRoutes);
// The array name again, in another scope.
const moreRoutes = () => {
  const pressRoutes = [route("photos", "./photos.tsx")];
  return prefix("media", pressRoutes);
};

export default [...prefix(PRESS, pressRoutes), ...moreRoutes(), ...localized("en")] satisfies RouteConfig;
