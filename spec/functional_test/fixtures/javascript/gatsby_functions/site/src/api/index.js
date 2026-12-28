export default function handler(req, res) {
  res.json({ lang: req.query.lang })
}
