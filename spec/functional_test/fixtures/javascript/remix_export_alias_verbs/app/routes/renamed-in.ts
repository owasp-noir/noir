const read = async () => new Response("ready");
const save = async () => new Response("saved");
export { read as loader, save as action };
