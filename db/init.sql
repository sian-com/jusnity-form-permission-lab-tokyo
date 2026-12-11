-- 教材用の架空データだけを入れる。実在の人物・団体・サービスとは関係ありません。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE lab_accounts (
    account_id   integer PRIMARY KEY,
    login_token  text UNIQUE NOT NULL,
    role         text NOT NULL CHECK (role IN ('staff', 'respondent', 'client_reviewer')),
    display_name text NOT NULL
);

-- 申込フォームの設定。
-- response_visibility: 回答（申込内容）の一覧を誰が見られるか
--   staff_only      … 運営担当（staff）だけ
--   all_respondents … 運営担当に加え、そのフォームに申し込んだ申込者全員
-- registered_to_client: 発注者側の設定確認一覧（/api/oversight/forms）に載るかどうか
-- settings_version: 設定を変えるたびに 1 増える（ダブルチェックの対象版）
CREATE TABLE lab_forms (
    form_id              serial PRIMARY KEY,
    form_code            text UNIQUE NOT NULL,
    title                text NOT NULL,
    response_visibility  text NOT NULL DEFAULT 'all_respondents',
    has_personal_fields  boolean NOT NULL DEFAULT TRUE,
    status               text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'open', 'closed')),
    created_by           integer NOT NULL REFERENCES lab_accounts(account_id),
    registered_to_client boolean NOT NULL DEFAULT FALSE,
    settings_version     integer NOT NULL DEFAULT 1,
    created_at           timestamptz NOT NULL DEFAULT now()
);

-- 申込内容（氏名・ニックネーム・生年月日・メールアドレスの4項目）
CREATE TABLE lab_responses (
    response_id   serial PRIMARY KEY,
    form_id       integer NOT NULL REFERENCES lab_forms(form_id),
    respondent_id integer NOT NULL REFERENCES lab_accounts(account_id),
    full_name     text NOT NULL,
    nickname      text NOT NULL,
    birth_date    date NOT NULL,
    email         text NOT NULL,
    submitted_at  timestamptz NOT NULL DEFAULT now()
);

-- 公開前の確認（ダブルチェック）の記録
CREATE TABLE lab_form_reviews (
    review_id               serial PRIMARY KEY,
    form_id                 integer NOT NULL REFERENCES lab_forms(form_id),
    reviewer_id             integer NOT NULL REFERENCES lab_accounts(account_id),
    settings_version        integer NOT NULL,
    respondent_view_checked boolean NOT NULL,
    reviewed_at             timestamptz NOT NULL DEFAULT now()
);

-- 回答一覧の閲覧記録（個人情報の本文やトークンは入れない）
CREATE TABLE lab_access_events (
    event_id       bigserial PRIMARY KEY,
    actor_id       integer,
    form_code      text NOT NULL,
    action         text NOT NULL,
    decision       text NOT NULL,
    returned_count integer NOT NULL DEFAULT 0,
    created_at     timestamptz NOT NULL DEFAULT now()
);

INSERT INTO lab_accounts (account_id, login_token, role, display_name) VALUES
    (1,  'tok_staff_alpha',     'staff',           '運営担当 A（デモ）'),
    (2,  'tok_staff_bravo',     'staff',           '運営担当 B（デモ）'),
    (3,  'tok_client_reviewer', 'client_reviewer', '発注者の確認担当（デモ）'),
    (11, 'tok_resp_01',         'respondent',      '山田 太郎'),
    (12, 'tok_resp_02',         'respondent',      '佐藤 花子'),
    (13, 'tok_resp_03',         'respondent',      '鈴木 一郎'),
    (14, 'tok_resp_04',         'respondent',      '高橋 美咲'),
    (15, 'tok_resp_05',         'respondent',      '田中 健太'),
    (16, 'tok_resp_06',         'respondent',      '伊藤 彩'),
    (17, 'tok_resp_07',         'respondent',      '未申込の利用者（デモ）');

-- 設定ミス：申込者全員が回答一覧を見られる設定のまま公開され、発注者の確認一覧にも登録されていない
INSERT INTO lab_forms (form_code, title, response_visibility, has_personal_fields, status, created_by, registered_to_client) VALUES
    ('F-EV-01', 'デモイベント参加申込フォーム', 'all_respondents', TRUE, 'open',   1, FALSE),
    ('F-SV-02', 'デモ満足度アンケート',         'staff_only',      TRUE, 'closed', 2, TRUE);

INSERT INTO lab_responses (form_id, respondent_id, full_name, nickname, birth_date, email)
SELECT f.form_id, v.respondent_id, v.full_name, v.nickname, v.birth_date::date, v.email
FROM lab_forms f
CROSS JOIN (VALUES
    (11, '山田 太郎', 'やまちゃん', '1990-04-01', 'taro.yamada@example.invalid'),
    (12, '佐藤 花子', 'はなこ',     '1992-08-15', 'hanako.sato@example.invalid'),
    (13, '鈴木 一郎', 'いっちゃん', '1985-11-23', 'ichiro.suzuki@example.invalid'),
    (14, '高橋 美咲', 'みさき',     '1998-02-10', 'misaki.takahashi@example.invalid'),
    (15, '田中 健太', 'けんた',     '2001-06-30', 'kenta.tanaka@example.invalid'),
    (16, '伊藤 彩',   'あや',       '1979-12-05', 'aya.ito@example.invalid')
) AS v(respondent_id, full_name, nickname, birth_date, email)
WHERE f.form_code = 'F-EV-01'
ORDER BY v.respondent_id;

-- アプリ接続ロール（非スーパーユーザー）。テーブル単位で必要な操作だけを付与する
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_accounts TO lab_app;
GRANT SELECT, INSERT, UPDATE ON lab_forms TO lab_app;
GRANT SELECT, INSERT ON lab_responses TO lab_app;
GRANT SELECT, INSERT ON lab_form_reviews TO lab_app;
GRANT INSERT ON lab_access_events TO lab_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO lab_app;
