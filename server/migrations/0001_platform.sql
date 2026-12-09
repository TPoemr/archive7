CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'archive7_app') THEN
    CREATE ROLE archive7_app NOLOGIN NOBYPASSRLS;
  END IF;
END
$$;

CREATE TABLE tenants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id)
);

CREATE TABLE organizations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES tenants(id),
  name text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id)
);

CREATE TABLE identities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES tenants(id),
  issuer text NOT NULL,
  subject text NOT NULL,
  display_name text NOT NULL,
  email text,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, issuer, subject),
  UNIQUE (tenant_id, id)
);

CREATE TABLE memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES tenants(id),
  identity_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  role text NOT NULL CHECK (role IN ('admin','archivist','reader')),
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, identity_id) REFERENCES identities(tenant_id, id),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  UNIQUE (tenant_id, identity_id, organization_id)
);
CREATE UNIQUE INDEX memberships_identity_pair ON memberships(tenant_id, identity_id, id);

CREATE TABLE repositories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  code text NOT NULL,
  name text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  UNIQUE (tenant_id, organization_id, code),
  UNIQUE (tenant_id, id)
);

CREATE TABLE archival_units (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  repository_id uuid NOT NULL,
  accession_id text NOT NULL,
  parent_id uuid,
  archive_number text NOT NULL,
  title text NOT NULL,
  description text NOT NULL DEFAULT '',
  access_level text NOT NULL DEFAULT 'internal',
  created_at timestamptz NOT NULL DEFAULT now(),
  disposed_at timestamptz,
  search_vector tsvector GENERATED ALWAYS AS (
    to_tsvector('simple',
      coalesce(title,'') || ' ' || coalesce(description,'') || ' ' ||
      coalesce(archive_number,'') || ' ' || coalesce(accession_id,''))
  ) STORED,
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  FOREIGN KEY (tenant_id, repository_id) REFERENCES repositories(tenant_id, id),
  FOREIGN KEY (tenant_id, parent_id) REFERENCES archival_units(tenant_id, id),
  UNIQUE (tenant_id, repository_id, archive_number),
  UNIQUE (tenant_id, id)
);
CREATE INDEX archival_units_search ON archival_units USING gin(search_vector);
CREATE INDEX archival_units_scope ON archival_units(tenant_id, organization_id, repository_id);

CREATE TABLE content_objects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  unit_id uuid NOT NULL,
  name text NOT NULL,
  mime text NOT NULL,
  size bigint NOT NULL CHECK (size >= 0),
  sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  access_level text NOT NULL DEFAULT 'internal',
  object_key text,
  wrapped_data_key bytea,
  kms_key_id text,
  segments_json jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  FOREIGN KEY (tenant_id, unit_id) REFERENCES archival_units(tenant_id, id),
  UNIQUE (tenant_id, id)
);
CREATE INDEX content_objects_unit ON content_objects(tenant_id, organization_id, unit_id);
CREATE UNIQUE INDEX content_objects_dedupe ON content_objects(tenant_id, sha256);

CREATE TABLE acl_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  resource_id text NOT NULL,
  subject_type text NOT NULL CHECK (subject_type IN ('user','role')),
  subject_id text NOT NULL,
  effect text NOT NULL CHECK (effect IN ('allow','deny')),
  permissions jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id)
);
CREATE INDEX acl_entries_resource ON acl_entries(tenant_id, organization_id, resource_id);

CREATE TABLE sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  identity_id uuid NOT NULL,
  refresh_hash text NOT NULL UNIQUE,
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, identity_id) REFERENCES identities(tenant_id, id)
);
CREATE INDEX sessions_identity ON sessions(tenant_id, identity_id, expires_at);

CREATE TABLE audit_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  sequence bigint NOT NULL,
  actor_id text NOT NULL,
  action text NOT NULL,
  subject_type text NOT NULL,
  subject_id text NOT NULL,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  previous_hash text NOT NULL,
  event_hash text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  UNIQUE (tenant_id, organization_id, sequence)
);
CREATE INDEX audit_events_subject ON audit_events(tenant_id, organization_id, subject_id, sequence);

CREATE TABLE upload_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  object_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'queued',
  total_bytes bigint NOT NULL DEFAULT 0,
  processed_bytes bigint NOT NULL DEFAULT 0,
  error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id),
  FOREIGN KEY (tenant_id, object_id) REFERENCES content_objects(tenant_id, id)
);

CREATE TABLE backup_manifests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  organization_id uuid NOT NULL,
  database_lsn text NOT NULL,
  object_count bigint NOT NULL,
  manifest_sha256 text NOT NULL,
  storage_uri text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  verified_at timestamptz,
  FOREIGN KEY (tenant_id, organization_id) REFERENCES organizations(tenant_id, id)
);

GRANT USAGE ON SCHEMA public TO archive7_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO archive7_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO archive7_app;

DO $$
DECLARE table_name text;
BEGIN
  FOR table_name IN
    SELECT tablename FROM pg_tables WHERE schemaname = 'public'
      AND tablename IN ('organizations','identities','memberships',
        'repositories','archival_units','content_objects','acl_entries','sessions',
        'audit_events','upload_jobs','backup_manifests')
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', table_name);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', table_name);
    EXECUTE format(
      $policy$CREATE POLICY tenant_isolation ON %I USING (tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid) WITH CHECK (tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid)$policy$,
      table_name);
  END LOOP;
END
$$;

ALTER TABLE tenants ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenants FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON tenants
  USING (id = nullif(current_setting('app.tenant_id', true), '')::uuid)
  WITH CHECK (id = nullif(current_setting('app.tenant_id', true), '')::uuid);

CREATE TABLE IF NOT EXISTS schema_migrations (
  version text PRIMARY KEY,
  applied_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO schema_migrations(version) VALUES ('0001_platform')
ON CONFLICT (version) DO NOTHING;
