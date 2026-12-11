export default async function Page({ params }) { const { teamId, memberId } = await params; return <div>{teamId}{memberId}</div> }
