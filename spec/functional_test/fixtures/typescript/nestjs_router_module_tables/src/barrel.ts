import { chainedRoutes } from './tables';

export * from './star.routes';
export { routes as renamedRoutes } from './renamed.routes';
// Imported first, exported after.
export { chainedRoutes as routes };
// Two modules export `clash`: neither wins.
export * from './clash_a';
export * from './clash_b';
