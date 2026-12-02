-- CityCare live assignment workflow compatibility.
-- This migration is intentionally separate from the checked-in initial migrations.
-- It validates the live column contract before changing anything and preserves all existing assignment rows.
begin;

do $$
declare
  missing text[] := array[]::text[];
  required record;
begin
  for required in
    select * from (values
      ('worker_assignments','complaint_id'),('worker_assignments','worker_id'),
      ('worker_assignments','assigned_by'),('worker_assignments','assignment_status'),
      ('worker_assignments','assigned_at'),('worker_assignments','deadline'),
      ('workers','id'),('workers','profile_id'),('workers','availability'),
      ('complaints','id'),('complaints','status'),('complaints','deadline'),('complaints','updated_at'),
      ('notifications','user_id'),('notifications','complaint_id'),('notifications','title'),
      ('notifications','message'),('notifications','is_read'),('profiles','id'),('profiles','role'),
      ('complaint_updates','complaint_id'),('complaint_updates','actor_id'),
      ('complaint_updates','previous_status'),('complaint_updates','new_status'),('complaint_updates','remarks'),
      ('audit_logs','actor_id'),('audit_logs','action'),('audit_logs','entity_type'),('audit_logs','entity_id'),('audit_logs','details')
    ) as expected(table_name,column_name)
  loop
    if not exists (
      select 1 from information_schema.columns c
      where c.table_schema='public' and c.table_name=required.table_name and c.column_name=required.column_name
    ) then
      missing := array_append(missing, required.table_name||'.'||required.column_name);
    end if;
  end loop;
  if to_regprocedure('public.current_role()') is null then
    raise exception 'CityCare current_role() function is missing; migration stopped';
  end if;
  if cardinality(missing)>0 then
    raise exception 'CityCare live schema does not match expected assignment fields: %', array_to_string(missing, ', ');
  end if;
end $$;

alter table public.worker_assignments
  add column if not exists instructions text,
  add column if not exists reassignment_reason text;

create or replace function public.assign_complaint_v2(
  target_complaint uuid,
  target_worker uuid,
  target_deadline timestamptz,
  target_instructions text default null,
  target_reason text default null
) returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  complaint_row public.complaints%rowtype;
  worker_row public.workers%rowtype;
  previous_profile uuid;
  previous_worker uuid;
  assignment_key uuid;
  was_assigned boolean := false;
begin
  if coalesce(public.current_role()::text='admin',false) is not true then
    raise exception 'Administrator access required';
  end if;

  select * into complaint_row from public.complaints where id=target_complaint for update;
  if complaint_row.id is null then raise exception 'Complaint not found'; end if;
  if complaint_row.status not in ('Verified','Assigned','In Progress') then
    raise exception 'Complaint must be verified or active before assignment or reassignment';
  end if;
  if target_deadline is null or target_deadline<=now() then
    raise exception 'Deadline must be in the future';
  end if;

  select w.* into worker_row
  from public.workers w join public.profiles p on p.id=w.profile_id
  where w.profile_id=target_worker and p.role::text='worker' and w.availability<>'unavailable';
  if worker_row.id is null then raise exception 'Worker is unavailable or not configured'; end if;

  select a.worker_id,w.profile_id into previous_worker,previous_profile
  from public.worker_assignments a join public.workers w on w.id=a.worker_id
  where a.complaint_id=target_complaint
    and a.assignment_status in ('assigned','accepted','in_progress','submitted')
  order by a.assigned_at desc limit 1 for update of a;
  was_assigned := previous_worker is not null;
  if was_assigned and previous_profile=target_worker then
    raise exception 'Complaint is already assigned to this worker';
  end if;
  if was_assigned and nullif(trim(target_reason),'') is null then
    raise exception 'A reason is required to reassign this complaint';
  end if;

  update public.worker_assignments
    set assignment_status='reassigned'
    where complaint_id=target_complaint
      and assignment_status in ('assigned','accepted','in_progress','submitted');

  insert into public.worker_assignments(
    complaint_id,worker_id,assigned_by,deadline,assignment_status,instructions,reassignment_reason
  ) values (
    target_complaint,worker_row.id,auth.uid(),target_deadline,'assigned',
    nullif(trim(target_instructions),''),nullif(trim(target_reason),'')
  ) returning id into assignment_key;

  update public.complaints set status=case when complaint_row.status='Verified' then 'Assigned'::public.complaint_status else complaint_row.status end,deadline=target_deadline,updated_at=now()
  where id=target_complaint;
  if was_assigned then
    insert into public.complaint_updates(complaint_id,actor_id,previous_status,new_status,remarks)
    values(target_complaint,auth.uid(),'Assigned','Assigned','Worker assignment changed');
  end if;

  insert into public.notifications(user_id,complaint_id,title,message,is_read)
  values(target_worker,target_complaint,case when was_assigned then 'Task reassigned' else 'New task assigned' end,
    case when was_assigned then 'A civic issue has been reassigned to you.' else 'A civic issue has been assigned to you.' end,false);
  if previous_profile is not null then
    insert into public.notifications(user_id,complaint_id,title,message,is_read)
    values(previous_profile,target_complaint,'Task reassigned','This complaint has been reassigned to another worker.',false);
  end if;

  insert into public.audit_logs(actor_id,action,entity_type,entity_id,details)
  values(auth.uid(),case when was_assigned then 'complaint.reassigned' else 'complaint.assigned' end,
    'complaint',target_complaint,jsonb_build_object('worker_id',worker_row.id,'deadline',target_deadline,
    'assignment_id',assignment_key,'reason',nullif(trim(target_reason),'')));

  return assignment_key;
end;
$$;

create or replace function public.accept_worker_assignment(target_assignment uuid)
returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  assignment_key uuid;
begin
  if coalesce(public.current_role()::text='worker',false) is not true then
    raise exception 'Worker access required';
  end if;
  update public.worker_assignments a set assignment_status='accepted'
  from public.workers w
  where a.id=target_assignment and w.id=a.worker_id and w.profile_id=auth.uid()
    and a.assignment_status='assigned'
  returning a.id into assignment_key;
  if assignment_key is null then
    raise exception 'Assignment is unavailable or has already changed';
  end if;
  insert into public.complaint_updates(complaint_id,actor_id,previous_status,new_status,remarks)
  select a.complaint_id,auth.uid(),'Assigned','Assigned','Worker accepted assignment'
  from public.worker_assignments a where a.id=assignment_key;
  return assignment_key;
end;
$$;


create or replace function public.activate_worker_assignment(target_assignment uuid)
returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  assignment_key uuid;
  complaint_key uuid;
  complaint_state public.complaint_status;
begin
  if coalesce(public.current_role()::text='worker',false) is not true then
    raise exception 'Worker access required';
  end if;
  select a.complaint_id into complaint_key
  from public.worker_assignments a join public.workers w on w.id=a.worker_id
  where a.id=target_assignment and w.profile_id=auth.uid() and a.assignment_status='accepted'
  for update of a;
  if complaint_key is null then raise exception 'Accepted assignment is unavailable'; end if;
  select status into complaint_state from public.complaints where id=complaint_key for update;
  if complaint_state not in ('Assigned','In Progress') then raise exception 'Complaint is no longer active'; end if;
  update public.worker_assignments set assignment_status='in_progress' where id=target_assignment;
  if complaint_state='Assigned' then
    update public.complaints set status='In Progress',updated_at=now() where id=complaint_key;
  end if;
  if complaint_state='In Progress' then
    insert into public.complaint_updates(complaint_id,actor_id,previous_status,new_status,remarks)
    values(complaint_key,auth.uid(),complaint_state,complaint_state,'Worker started work on reassigned task');
  end if;
  return target_assignment;
end;
$$;

revoke all on function public.activate_worker_assignment(uuid) from public, anon;
grant execute on function public.activate_worker_assignment(uuid) to authenticated;

create or replace function public.review_worker_resolution(
  target_complaint uuid,
  approve boolean,
  review_reason text default null
) returns void
language plpgsql
security definer
set search_path=public
as $$
declare
  complaint_row public.complaints%rowtype;
  assignment_row public.worker_assignments%rowtype;
  worker_profile uuid;
begin
  if coalesce(public.current_role()::text='admin',false) is not true then
    raise exception 'Administrator access required';
  end if;
  select * into complaint_row from public.complaints where id=target_complaint for update;
  if complaint_row.id is null then raise exception 'Complaint not found'; end if;
  if complaint_row.status<>'Resolution Submitted' then
    raise exception 'Only submitted resolutions can be reviewed';
  end if;
  if not approve and nullif(trim(review_reason),'') is null then
    raise exception 'A reason is required to reject submitted work';
  end if;
  select * into assignment_row from public.worker_assignments
  where complaint_id=target_complaint and assignment_status='submitted'
  order by assigned_at desc limit 1 for update;
  if assignment_row.id is null then raise exception 'Submitted assignment not found'; end if;
  select profile_id into worker_profile from public.workers where id=assignment_row.worker_id;
  if approve then
    update public.worker_assignments set assignment_status='completed' where id=assignment_row.id;
    update public.complaints set status='Resolved',resolved_at=now(),updated_at=now(),admin_remarks=null
      where id=target_complaint;
  else
    update public.worker_assignments set assignment_status='in_progress' where id=assignment_row.id;
    update public.complaints set status='In Progress',updated_at=now(),admin_remarks=nullif(trim(review_reason),'')
      where id=target_complaint;
  end if;
  if worker_profile is not null then
    insert into public.notifications(user_id,complaint_id,title,message,is_read)
    values(worker_profile,target_complaint,
      case when approve then 'Work approved' else 'Work needs changes' end,
      case when approve then 'Your submitted repair evidence was approved.' else 'Your submitted repair needs changes: '||trim(review_reason) end,false);
  end if;
  insert into public.audit_logs(actor_id,action,entity_type,entity_id,details)
  values(auth.uid(),case when approve then 'resolution.approved' else 'resolution.rejected' end,
    'complaint',target_complaint,jsonb_build_object('assignment_id',assignment_row.id,'reason',nullif(trim(review_reason),'')));
end;
$$;

revoke all on function public.review_worker_resolution(uuid,boolean,text) from public, anon;
grant execute on function public.review_worker_resolution(uuid,boolean,text) to authenticated;

revoke all on function public.assign_complaint_v2(uuid,uuid,timestamptz,text,text) from public, anon;
revoke all on function public.accept_worker_assignment(uuid) from public, anon;
grant execute on function public.assign_complaint_v2(uuid,uuid,timestamptz,text,text) to authenticated;
grant execute on function public.accept_worker_assignment(uuid) to authenticated;

commit;
