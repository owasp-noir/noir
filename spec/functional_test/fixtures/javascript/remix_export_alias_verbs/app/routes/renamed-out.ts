const loader = async () => new Response("ready");
const action = async () => new Response("saved");
export { loader as status, action as save };
