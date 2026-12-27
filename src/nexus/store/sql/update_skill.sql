-- Full-metadata skill update (the registry merges the PATCH first).
update skill set
  name = $2,
  description = $3,
  body = $4,
  updated_at = now()
where id = $1
returning id
