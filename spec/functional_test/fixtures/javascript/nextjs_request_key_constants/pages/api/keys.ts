const TOKEN = `x-\u0069d`;
export default function handler(req, res) { return res.json(req['headers'][TOKEN]); }
