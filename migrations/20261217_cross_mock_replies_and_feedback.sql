-- Keep one participation row per member; additional speeches never inflate attendance.
ALTER TABLE public.dk_cross_debates ADD COLUMN IF NOT EXISTS extra_speeches jsonb NOT NULL DEFAULT '[]';
ALTER TABLE public.dk_cross_participants ADD COLUMN IF NOT EXISTS adj_feedback text NOT NULL DEFAULT '';

CREATE OR REPLACE FUNCTION public.dk_cross_room_revision(game uuid) RETURNS text
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT md5(to_jsonb(d)::text || coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.member_key)::text
   FROM public.dk_cross_participants p WHERE p.debate_id=d.id), '[]'))
 FROM public.dk_cross_debates d WHERE d.id=game
$$;

CREATE OR REPLACE FUNCTION public.dk_cross_debates_feed_v3()
RETURNS TABLE(id uuid,debated_on date,opponent text,format text,round_label text,motion text,info_slide text,
 participants jsonb,motion_reference text,created_at timestamptz,extra_speeches jsonb,revision text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT f.id,f.debated_on,f.opponent,f.format,f.round_label,f.motion,f.info_slide,
  (SELECT jsonb_agg(e.item || jsonb_build_object('adj_feedback',p.adj_feedback) ORDER BY e.ord)
   FROM jsonb_array_elements(f.participants) WITH ORDINALITY e(item,ord)
   JOIN public.dk_cross_participants p ON p.debate_id=f.id AND p.member_key=e.item->>'member_key'),
  f.motion_reference,d.created_at,
  coalesce((SELECT jsonb_agg(e.item ORDER BY e.ord) FROM jsonb_array_elements(d.extra_speeches) WITH ORDINALITY e(item,ord)
   WHERE EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=d.id AND NOT p.withdrawn AND p.role='Speaker'
    AND p.member_key=e.item->>'member_key' AND p.team_slot=(e.item->>'team_slot')::integer)), '[]'),
  public.dk_cross_room_revision(d.id)
 FROM public.dk_cross_debates_feed_v2() f JOIN public.dk_cross_debates d ON d.id=f.id
 ORDER BY d.debated_on DESC,d.created_at DESC,d.id
$$;

CREATE OR REPLACE FUNCTION public.dk_cross_save_room_v3(payload jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor text:=public.dk_cross_actor(); game uuid:=(payload->>'game')::uuid;
 day date:=(payload->>'debated_on')::date; fmt text:=payload->>'format'; against text:=btrim(coalesce(payload->>'opponent',''));
 motion_text text:=btrim(payload->>'motion'); slide text:=btrim(coalesce(payload->>'info_slide',''));
 reference_text text:=btrim(coalesce(payload->>'motion_reference','')); entries jsonb:=payload->'participants'; extras jsonb:='[]';
 room text:='Cross mock'; ident text; team_cap integer; speaker_cap integer; old public.dk_cross_debates%ROWTYPE;
 item jsonb; key text; kind text; participant_role text; slot integer; pos integer; mark numeric; feedback text;
BEGIN
 IF day IS NULL OR day>(now() AT TIME ZONE 'Asia/Kolkata')::date OR fmt IS NULL OR fmt NOT IN ('AP','BP')
  OR coalesce(length(motion_text),0) NOT BETWEEN 1 AND 2000 OR length(against)>160 OR length(slide)>5000 OR length(reference_text)>80
 THEN RAISE EXCEPTION 'Enter a valid date, format and motion'; END IF;
 IF jsonb_typeof(entries) IS DISTINCT FROM 'array' OR jsonb_array_length(entries) NOT BETWEEN 1 AND 100
 THEN RAISE EXCEPTION 'Select at least one registered participant'; END IF;
 team_cap:=CASE WHEN fmt='AP' THEN 2 ELSE 3 END; speaker_cap:=CASE WHEN fmt='AP' THEN 3 ELSE 2 END;
 FOR item IN SELECT * FROM jsonb_array_elements(entries) LOOP
  key:=item->>'member_key'; participant_role:=item->>'role'; kind:=coalesce(item->>'speech_kind','substantive');
  slot:=(item->>'team_slot')::integer; pos:=(item->>'speaker_position')::integer;
  feedback:=btrim(coalesce(item->>'adj_feedback',''));
  IF NOT EXISTS(SELECT 1 FROM public.dk_cross_roster r WHERE r.member_key=key AND (r.active OR EXISTS(
     SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key=r.member_key AND NOT p.withdrawn)))
  THEN RAISE EXCEPTION 'Select a registered member'; END IF;
  IF participant_role='Speaker' THEN
   mark:=(item->>'speaker_score')::numeric;
   IF slot IS NULL OR slot NOT BETWEEN 1 AND team_cap OR kind NOT IN ('substantive','reply') OR feedback<>''
    OR (pos IS NOT NULL AND (kind='reply' OR pos NOT BETWEEN 1 AND speaker_cap))
    OR (mark IS NOT NULL AND (mod(mark*2,1)<>0 OR (kind='reply' AND mark NOT BETWEEN 30 AND 50) OR (kind='substantive' AND mark NOT BETWEEN 60 AND 100)))
   THEN RAISE EXCEPTION 'Enter a valid speech, position and half-point score'; END IF;
   IF kind='reply' AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s WHERE s->>'member_key'=key AND s->>'role'='Speaker'
     AND (s->>'team_slot')::integer=slot AND coalesce(s->>'speech_kind','substantive')='substantive')
   THEN RAISE EXCEPTION 'Choose a substantive speaker from the same team for the reply'; END IF;
  ELSIF participant_role='Adjudicator' THEN
   mark:=(item->>'adj_score')::numeric;
   IF slot IS NOT NULL OR pos IS NOT NULL OR kind<>'substantive' OR length(feedback)>2000
    OR (mark IS NOT NULL AND (mark NOT BETWEEN 1 AND 10 OR mod(mark*2,1)<>0))
   THEN RAISE EXCEPTION 'Enter a valid adjudicator score or feedback'; END IF;
  ELSE RAISE EXCEPTION 'Select a valid participant role'; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s GROUP BY s->>'member_key'
   HAVING count(DISTINCT jsonb_build_array(s->>'role',(s->>'team_slot')::integer))>1 OR (count(*)>1 AND min(s->>'role')='Adjudicator'))
 THEN RAISE EXCEPTION 'A member must stay on one team or appear once as an adjudicator'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s WHERE s->>'role'='Speaker' GROUP BY (s->>'team_slot')::integer
   HAVING count(*) FILTER (WHERE coalesce(s->>'speech_kind','substantive')='substantive')>speaker_cap OR count(*) FILTER (WHERE s->>'speech_kind'='reply')>1)
 THEN RAISE EXCEPTION 'Too many speeches on one team'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s WHERE s->>'speaker_position' IS NOT NULL
   GROUP BY (s->>'team_slot')::integer,(s->>'speaker_position')::integer HAVING count(*)>1)
 THEN RAISE EXCEPTION 'Two speeches cannot share the same position on one team'; END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(day::text,fmt)::text,0));
 IF game IS NOT NULL THEN
  SELECT d.* INTO old FROM public.dk_cross_debates d WHERE d.id=game FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cross mock not found'; END IF;
  IF public.dk_cross_room_revision(game) IS DISTINCT FROM payload->>'revision'
  THEN RAISE EXCEPTION 'This cross mock changed. Reopen it before saving'; END IF;
  room:=old.round_label;
 END IF;
 IF EXISTS(SELECT 1 FROM public.dk_cross_debates d WHERE d.id IS DISTINCT FROM game AND d.debated_on=day AND d.format=fmt
    AND public.dk_cross_motion_match(d.motion,motion_text)>=0.9 AND coalesce(public.dk_cross_uni_match(d.opponent,against),1)>=0.9)
 THEN RAISE EXCEPTION 'A matching cross mock already exists. Open it from the archive to edit it'; END IF;
 ident:=encode(sha256(convert_to(jsonb_build_array(day::text,fmt,public.dk_cross_key(against),public.dk_cross_key(room),public.dk_cross_key(motion_text))::text,'UTF8')),'hex');
 IF game IS NULL THEN
  INSERT INTO public.dk_cross_debates(debated_on,opponent,format,round_label,motion,info_slide,motion_reference,fingerprint,created_by)
  VALUES(day,against,fmt,room,motion_text,slide,reference_text,ident,auth.uid()) RETURNING id INTO game;
 ELSE
  UPDATE public.dk_cross_debates SET debated_on=day,opponent=against,format=fmt,motion=motion_text,info_slide=slide,motion_reference=reference_text,fingerprint=ident WHERE id=game;
 END IF;
 IF EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.withdrawn AND NOT p.removed_by_lineup_edit
   AND p.member_key<>actor AND EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s WHERE s->>'member_key'=p.member_key))
 THEN RAISE EXCEPTION 'A member who withdrew cannot be re-added by another account'; END IF;
 UPDATE public.dk_cross_participants p SET withdrawn=true,removed_by_lineup_edit=true WHERE p.debate_id=game AND NOT p.withdrawn
  AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(entries) s WHERE s->>'member_key'=p.member_key);
 FOR item IN SELECT DISTINCT ON (e.item->>'member_key') e.item FROM jsonb_array_elements(entries) WITH ORDINALITY e(item,ord)
  WHERE e.item->>'speech_kind' IS DISTINCT FROM 'reply' ORDER BY e.item->>'member_key',e.ord LOOP
  key:=item->>'member_key'; participant_role:=item->>'role'; slot:=(item->>'team_slot')::integer;
  INSERT INTO public.dk_cross_participants AS p(debate_id,member_key,role,team_slot,speaker_score,adj_score,
   speaker_position,adj_feedback,submitted_by,confirmed,withdrawn,removed_by_lineup_edit,score_set_by_member,position_set_by_member)
  VALUES(game,key,participant_role,slot,CASE WHEN participant_role='Speaker' THEN (item->>'speaker_score')::numeric END,
   CASE WHEN participant_role='Adjudicator' THEN (item->>'adj_score')::numeric END,
   (item->>'speaker_position')::integer,btrim(coalesce(item->>'adj_feedback','')),auth.uid(),key=actor,false,false,key=actor,key=actor)
  ON CONFLICT (debate_id,member_key) DO UPDATE SET role=excluded.role,team_slot=excluded.team_slot,speaker_score=excluded.speaker_score,
   adj_score=excluded.adj_score,speaker_position=excluded.speaker_position,adj_feedback=excluded.adj_feedback,
   confirmed=p.confirmed OR excluded.confirmed,withdrawn=false,removed_by_lineup_edit=false,
   score_set_by_member=CASE WHEN (p.speaker_score,p.adj_score) IS DISTINCT FROM (excluded.speaker_score,excluded.adj_score) THEN key=actor ELSE p.score_set_by_member END,
   position_set_by_member=CASE WHEN p.speaker_position IS DISTINCT FROM excluded.speaker_position THEN key=actor ELSE p.position_set_by_member END;
 END LOOP;
 SELECT coalesce(jsonb_agg(jsonb_build_object('member_key',s.item->>'member_key','team_slot',(s.item->>'team_slot')::integer,
   'speaker_score',(s.item->>'speaker_score')::numeric,'speaker_position',(s.item->>'speaker_position')::integer,
   'speech_kind',coalesce(s.item->>'speech_kind','substantive')) ORDER BY s.ord), '[]') INTO extras
 FROM (SELECT e.*, row_number() OVER(PARTITION BY e.item->>'member_key' ORDER BY (e.item->>'speech_kind' IS NOT DISTINCT FROM 'reply'),e.ord) AS n
   FROM jsonb_array_elements(entries) WITH ORDINALITY e(item,ord) WHERE e.item->>'role'='Speaker') s WHERE s.n>1;
 UPDATE public.dk_cross_debates SET extra_speeches=extras WHERE id=game;
 RETURN game;
EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'A matching cross mock already exists. Open it from the archive to edit it';
END $$;

REVOKE ALL ON FUNCTION public.dk_cross_room_revision(uuid),public.dk_cross_debates_feed_v3(),public.dk_cross_save_room_v3(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.dk_cross_debates_feed_v3() TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.dk_cross_save_room_v3(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
