CREATE OR REPLACE FUNCTION training_private.enqueue_invitation_notification() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
declare
  webhook_secret text;
  gateway_jwt text;
begin
  select decrypted_secret
    into webhook_secret
    from vault.decrypted_secrets
   where name = 'briq_invite_webhook_secret'
   limit 1;

  select decrypted_secret into gateway_jwt from vault.decrypted_secrets
   where name = 'briq_invite_gateway_anon_jwt' limit 1;

  if webhook_secret is null or gateway_jwt is null then
    raise warning 'Briq invitation webhook secret is not configured';
    return new;
  end if;

  perform net.http_post(
    url := 'https://qqrnhowpzecmmibztgul.supabase.co/functions/v1/notify-invitation-request',
    body := jsonb_build_object(
      'type', 'INSERT',
      'schema', 'training',
      'table', 'invitation_requests',
      'record', to_jsonb(new),
      'old_record', null
    ),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || gateway_jwt,
      'x-invite-webhook-secret', webhook_secret
    ),
    timeout_milliseconds := 5000
  );

  update training.invitation_requests
     set notified_at = clock_timestamp()
   where id = new.id
     and notified_at is null;

  return new;
exception
  when others then
    raise warning 'Could not queue Briq invitation notification (SQLSTATE %)', sqlstate;
    return new;
end;
$$;

alter table training.invitation_requests enable trigger invitation_request_email_webhook;
