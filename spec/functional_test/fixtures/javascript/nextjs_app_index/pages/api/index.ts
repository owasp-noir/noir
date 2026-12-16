export default function handler(req, res) {
  if (req.method === 'POST') return res.status(200).json({ route: 'pages api index' })
  return res.status(405).end()
}
