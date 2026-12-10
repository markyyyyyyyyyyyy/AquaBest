-- Link the existing Supabase Auth account to an active AquaBest owner/admin.
-- Run this in the Supabase SQL Editor for the same project used by the app.
-- This changes employee access only; it does not create or change a password.
DO $$
DECLARE
  target_email CONSTANT TEXT := 'giansalomon29@gmail.com';
  target_user_id UUID;
  existing_auth_user_id UUID;
  employee_id UUID;
  employee_name TEXT;
  employee_code_value TEXT;
BEGIN
  SELECT id, COALESCE(NULLIF(raw_user_meta_data->>'full_name', ''), 'Gian Salomon')
    INTO target_user_id, employee_name
  FROM auth.users
  WHERE lower(email) = target_email
  LIMIT 1;

  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'No Supabase Auth user found for %; create that Auth account first.', target_email;
  END IF;

  SELECT id INTO employee_id
  FROM public.employees
  WHERE auth_user_id = target_user_id
  LIMIT 1;

  IF employee_id IS NOT NULL THEN
    UPDATE public.employees
    SET email = target_email,
        role = 'owner',
        primary_role = 'owner',
        status = 'active',
        active = TRUE,
        updated_at = NOW()
    WHERE id = employee_id;
  ELSE
    SELECT id, auth_user_id INTO employee_id, existing_auth_user_id
    FROM public.employees
    WHERE lower(email) = target_email
    LIMIT 1;

    IF employee_id IS NOT NULL AND existing_auth_user_id IS NOT NULL THEN
      RAISE EXCEPTION 'This email is already linked to a different Auth user. Resolve the existing employee link before continuing.';
    END IF;

    IF employee_id IS NOT NULL THEN
      -- Reuse an existing employee row with this email when it is not linked yet.
      UPDATE public.employees
      SET auth_user_id = (SELECT id FROM auth.users WHERE lower(email) = target_email LIMIT 1),
          full_name = COALESCE(NULLIF(full_name, ''), employee_name),
          role = 'owner',
          primary_role = 'owner',
          status = 'active',
          active = TRUE,
          updated_at = NOW()
      WHERE id = employee_id;
    ELSE
      employee_code_value := 'EMP-' || upper(substr(replace(target_user_id::text, '-', ''), 1, 8));
      INSERT INTO public.employees (
        auth_user_id, employee_code, full_name, email, role, primary_role, status, active
      )
      VALUES (
        target_user_id, employee_code_value, employee_name, target_email,
        'owner', 'owner', 'active', TRUE
      );
    END IF;
  END IF;
END $$;

-- Confirm the account is linked to the role used by the admin workspace.
SELECT employee_code, full_name, email, role, status, auth_user_id
FROM public.employees
WHERE lower(email) = 'giansalomon29@gmail.com';
