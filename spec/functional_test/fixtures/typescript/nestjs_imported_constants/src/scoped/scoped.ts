export const SCOPED_USERS = 'scoped-users';
// Same names in nested scopes: not what the module exports.
export function helper() { const SCOPED_USERS = 'internal'; return SCOPED_USERS; }
export const tools = { run() { const SCOPED_USERS = 'method'; return SCOPED_USERS; } };
export const ORDERS = process.env.ORDERS_PATH;
const legacy = () => { const ORDERS = 'legacy-orders'; return ORDERS; };
