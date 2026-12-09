DELETE FROM oidc_login_states;
ALTER TABLE oidc_login_states ADD COLUMN IF NOT EXISTS tenant_id uuid;
ALTER TABLE oidc_login_states ALTER COLUMN tenant_id SET NOT NULL;

ALTER TABLE repositories
  ADD CONSTRAINT repositories_tenant_org_id_unique
  UNIQUE (tenant_id, organization_id, id);

ALTER TABLE archival_units
  ADD CONSTRAINT archival_units_tenant_org_id_unique
  UNIQUE (tenant_id, organization_id, id);
ALTER TABLE archival_units
  ADD CONSTRAINT archival_units_repository_org_fk
  FOREIGN KEY (tenant_id, organization_id, repository_id)
  REFERENCES repositories (tenant_id, organization_id, id);

ALTER TABLE content_objects
  ADD CONSTRAINT content_objects_tenant_org_id_unique
  UNIQUE (tenant_id, organization_id, id);
ALTER TABLE content_objects
  ADD CONSTRAINT content_objects_unit_org_fk
  FOREIGN KEY (tenant_id, organization_id, unit_id)
  REFERENCES archival_units (tenant_id, organization_id, id);

ALTER TABLE upload_jobs
  ADD CONSTRAINT upload_jobs_object_org_fk
  FOREIGN KEY (tenant_id, organization_id, object_id)
  REFERENCES content_objects (tenant_id, organization_id, id);
