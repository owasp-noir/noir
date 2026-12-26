import { type RouteConfig, index, prefix, route } from "@react-router/dev/routes";
import BOX, { CONCERTS_BASE, LABELS_BASE as LABELS, PATHS, PRESS_BASE, Section } from "./paths";
import * as P from "./paths";
import { splitRoutes, withLocale } from "./split-routes";

const VENUES = "venues";
const TICKETS = "/tickets";
const API = "api";
const FAQ_FILE = "./pages/faq.ts";
const PREVIEW = process.env.PREVIEW_BASE ?? "preview";
let SEASON = "spring";
SEASON = "autumn";

// The same name in two scopes, then as a parameter.
const BASE = "tours";
const archive = () => {
  const BASE = "archive";
  return prefix(BASE, [route("old", "./pages/archive-old.tsx")]);
};
const localized = (BASE: string) => prefix(BASE, [route("news", "./pages/news.tsx")]);

const pressRoutes = [route("kit", "./pages/press-kit.tsx")];
const docRoutes = [route("intro", "./pages/intro.tsx"), route("guide", "./pages/guide.tsx")];

// A copy of itself with a prefix, under a name that stays the same.
let userRoutes = [route(`${API}-users`, "./pages/users.tsx")];
userRoutes = prefix("v9", userRoutes);

export default [
  route("about", "./pages/about.tsx"),
  ...prefix(CONCERTS_BASE, [
    index("./pages/shows.tsx"),
    route(":city", "./pages/city.tsx"),
  ]),
  ...prefix(VENUES, [index("./pages/venues.tsx"), route(":venueId", "./pages/venue.tsx")]),
  route(`${VENUES}-map`, "./pages/venues-map.tsx"),
  route(`/${VENUES}/:venueId/seats`, "./pages/seats.tsx"),
  route(TICKETS, "./pages/tickets.tsx", [
    index("./pages/tickets-home.tsx"),
    route("refunds", "./pages/refunds.tsx"),
  ]),
  ...prefix(API, [
    route("status", "./pages/status.tsx"),
    ...prefix(`v${2}`, [route("orders", "./pages/orders.tsx")]),
  ]),
  ...prefix(PATHS.artists, [
    index("./pages/artists.tsx"),
    route(`:artistId/${PATHS.artist.edit}`, "./pages/artist-edit.tsx"),
  ]),
  route(Section.Merch, "./pages/merch.tsx"),
  route(LABELS, "./pages/labels.tsx"),
  route(BOX, "./pages/box-office.tsx"),
  route(P.STAGE, "./pages/stage.tsx"),
  route(API + "/concat", "./pages/concat.tsx"),
  ...prefix(BASE, [index("./pages/tours.tsx")]),
  ...archive(),
  ...prefix(PRESS_BASE, pressRoutes),
  route("faq", FAQ_FILE),
  // Not constants: left out, never reported under a guessed or missing prefix.
  ...localized("en"),
  route(SEASON, "./pages/season.tsx"),
  route(PREVIEW, "./pages/preview.tsx"),
  ...prefix(API, splitRoutes),
  // Moved or dropped on the way: left out as well.
  ...userRoutes,
  ...withLocale([route(`${API}-cart`, "./pages/cart.tsx")]),
  ...prefix(API, docRoutes.slice(1)),
] satisfies RouteConfig;
