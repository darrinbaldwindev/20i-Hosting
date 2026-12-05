<?php
// Public synthetic fixture only. No actual project exports or credentials.
function probe_require($condition, $code) {
    if (!$condition) {
        throw new RuntimeException($code);
    }
}
probe_require(wp_get_environment_type() === 'local' && !is_multisite(), 'LOCAL_SINGLE_SITE_REQUIRED');
probe_require(defined('WP_HTTP_BLOCK_EXTERNAL') && WP_HTTP_BLOCK_EXTERNAL, 'EXTERNAL_HTTP_BLOCK_REQUIRED');
$actor = get_user_by('login', 'probe_admin');
probe_require($actor && user_can($actor, 'manage_options'), 'TEST_ADMIN_REQUIRED');
wp_set_current_user($actor->ID);
require_once ABSPATH . 'wp-admin/includes/admin.php';
define('WP_LOAD_IMPORTERS', true);
define('WP_IMPORTING', true);
require_once ABSPATH . '20i-importer/wordpress-importer.php';
add_filter('import_allow_create_users', '__return_false');
add_filter('import_allow_fetch_attachments', '__return_false');
function probe_posts() {
    global $wpdb;
    $rows = $wpdb->get_results("SELECT * FROM {$wpdb->posts} ORDER BY ID", ARRAY_A);
    $result = array();
    foreach ($rows as $row) {
        $result[(int)$row['ID']] = $row;
    }
    return $result;
}
function probe_users() {
    global $wpdb;
    return $wpdb->get_col("SELECT ID FROM {$wpdb->users} ORDER BY ID");
}
function probe_wxr($kind) {
    $explicit = $kind === 'explicit';
    $author = $explicit ? '<wp:author><wp:author_id>900</wp:author_id><wp:author_login>synthetic-source</wp:author_login><wp:author_email>source@example.invalid</wp:author_email><wp:author_display_name>Synthetic Source</wp:author_display_name><wp:author_first_name>Synthetic</wp:author_first_name><wp:author_last_name>Source</wp:author_last_name></wp:author>' : '';
    $xml = '<?xml version="1.0" encoding="UTF-8"?>'
        . '<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:wp="http://wordpress.org/export/1.2/"'
        . ($explicit ? ' xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:excerpt="http://wordpress.org/export/1.2/excerpt/"' : '')
        . '><channel><title>Synthetic import probe</title><link>https://example.invalid/</link><description>Synthetic only</description><language>en</language><wp:wxr_version>1.2</wp:wxr_version><wp:base_site_url>https://example.invalid/</wp:base_site_url><wp:base_blog_url>https://example.invalid/</wp:base_blog_url>' . $author;
    foreach (array('post', 'page') as $i => $type) {
        // Deliberately collide source IDs with existing core sample records.
        $slug = "synthetic-$kind-$type";
        $xml .= "<item><title>$slug</title><content:encoded>&lt;p&gt;Synthetic fixture&lt;/p&gt;</content:encoded>";
        if ($explicit) {
            $xml .= '<dc:creator>synthetic-source</dc:creator><excerpt:encoded></excerpt:encoded><guid>https://example.invalid/' . $slug . '</guid><wp:post_date>2020-01-01 12:00:00</wp:post_date><wp:post_date_gmt>2020-01-01 12:00:00</wp:post_date_gmt><wp:post_password></wp:post_password><wp:menu_order>0</wp:menu_order>';
        }
        $xml .= '<wp:post_id>' . ($i + 1) . "</wp:post_id><wp:post_name>$slug</wp:post_name><wp:post_type>$type</wp:post_type><wp:status>draft</wp:status><wp:comment_status>closed</wp:comment_status><wp:ping_status>closed</wp:ping_status><wp:post_parent>0</wp:post_parent><wp:is_sticky>0</wp:is_sticky></item>";
    }
    return $xml . '</channel></rss>';
}
function probe_draft_readback($before, $after, $kind, $author_id) {
    $new = array_diff_key($after, $before);
    probe_require(count($new) === 2, 'IMPORT_COUNT_MISMATCH');
    foreach ($before as $id => $row) {
        probe_require(isset($after[$id]) && $after[$id] === $row, 'BASELINE_ROW_CHANGED');
    }
    foreach (array('post', 'page') as $type) {
        $slug = "synthetic-$kind-$type";
        $rows = array_values(array_filter($new, function ($r) use ($slug) { return $r['post_name'] === $slug; }));
        probe_require(count($rows) === 1, 'SLUG_COUNT_MISMATCH');
        $row = $rows[0];
        probe_require($row['post_title'] === $slug && $row['post_status'] === 'draft' && $row['post_type'] === $type
            && (int)$row['post_author'] === (int)$author_id && (int)$row['post_parent'] === 0
            && $row['comment_status'] === 'closed' && $row['ping_status'] === 'closed'
            && $row['post_date'] !== '0000-00-00 00:00:00'
            && $row['post_content'] === '<p>Synthetic fixture</p>'
            && !is_sticky((int)$row['ID']), 'DRAFT_READBACK_MISMATCH');
    }
}
function probe_readback_regressions($before, $after, $sparse_id, $author_id) {
    // Exercise the readback predicate with modified snapshots, without writing to WordPress.
    $mutations = array();
    foreach (array('post_content' => 'changed', 'post_status' => 'publish', 'post_author' => '0') as $field => $value) {
        $changed = $after;
        $changed[$sparse_id][$field] = $value;
        $mutations[$field] = array($changed, 'BASELINE_ROW_CHANGED');
    }
    $replacement = $after;
    unset($replacement[$sparse_id]);
    $replacement_id = max(array_keys($after)) + 1;
    $replacement[$replacement_id] = array_replace($after[$sparse_id], array(
        'ID' => (string)$replacement_id,
        'post_name' => 'unrelated-replacement',
    ));
    $mutations['replaced_row'] = array($replacement, 'IMPORT_COUNT_MISMATCH');

    $wrong_title = $after;
    $explicit_id = array_key_first(array_diff_key($after, $before));
    $wrong_title[$explicit_id]['post_title'] = 'wrong title';
    $mutations['post_title'] = array($wrong_title, 'DRAFT_READBACK_MISMATCH');

    foreach ($mutations as $name => list($snapshot, $expected_error)) {
        $actual_error = null;
        try {
            probe_draft_readback($before, $snapshot, 'explicit', $author_id);
        } catch (RuntimeException $error) {
            $actual_error = $error->getMessage();
        }
        probe_require($actual_error === $expected_error, "READBACK_REGRESSION_$name");
    }
    echo 'PASS readback regressions: all five invalid snapshots rejected' . PHP_EOL;
}
$initial = probe_posts();
$users = probe_users();
probe_require(isset($initial[1], $initial[2]), 'BASELINE_COLLISION_FIXTURE_REQUIRED');
$issues = array();
echo 'Importer 0.9.7, CLI PHP ' . PHP_VERSION . ', SimpleXML=' . (int) extension_loaded('simplexml') . ', XML=' . (int) extension_loaded('xml') . ', DOM=' . (int) extension_loaded('dom') . PHP_EOL;
foreach (array('sparse', 'explicit') as $kind) {
    $file = tempnam(sys_get_temp_dir(), '20i-wxr-');
    probe_require($file !== false, 'TEMPFILE_FAILED');
    try {
        probe_require(file_put_contents($file, probe_wxr($kind)) > 0, 'FIXTURE_WRITE_FAILED');
        $parser = new WXR_Parser();
        $data = $parser->parse($file);
        probe_require(!is_wp_error($data) && count($data['posts']) === 2, 'PARSE_FAILED');
        $candidate = extension_loaded('simplexml') ? new WXR_Parser_SimpleXML() :
            (extension_loaded('xml') ? new WXR_Parser_XML() : new WXR_Parser_XML_Processor());
        probe_require($candidate->parse($file) === $data, 'PARSER_SELECTION_UNVERIFIED');
        echo "Parser $kind: " . get_class($candidate) . PHP_EOL;
        $_POST = $kind === 'explicit' ? array('imported_authors' => array('synthetic-source'), 'user_map' => array($actor->ID)) : array();
        $importer = new WP_Import();
        $importer->fetch_attachments = false;
        // No uploaded attachment exists; use a guaranteed unused synthetic ID.
        $importer->id = 99999999;
        probe_require(!get_post($importer->id), 'CLEANUP_ID_COLLISION');
        $warnings = array();
        set_error_handler(function ($severity, $message, $source, $line) use (&$warnings) {
            $warnings[] = array($severity, basename($source), $line);
            return true;
        }, E_WARNING | E_NOTICE | E_USER_WARNING | E_USER_NOTICE);
        $before = probe_posts();
        ob_start();
        try {
            $importer->import($file, array('rewrite_urls' => false));
        } finally {
            ob_end_clean();
            restore_error_handler();
        }
        echo "PHP warning/notice count $kind: " . count($warnings) . PHP_EOL;
        if ($warnings) {
            echo json_encode($warnings) . PHP_EOL;
            $issues[] = "WARNINGS_$kind";
        }
        $after = probe_posts();
        probe_draft_readback($before, $after, $kind, $actor->ID);
        if ($kind === 'sparse') {
            $sparse_id = array_key_first(array_diff_key($after, $before));
        } else {
            probe_readback_regressions($before, $after, $sparse_id, $actor->ID);
        }
        probe_require(probe_users() === $users, 'USER_INVENTORY_CHANGED');
        echo "PASS $kind: two new drafts, intended author, all pre-existing rows unchanged, no new users" . PHP_EOL;
    } finally {
        unlink($file);
    }
}
probe_require(!$issues, 'IMPORT_WARNINGS_REQUIRE_REVIEW');
echo "SYNTHETIC_WXR_IMPORT_PASS_NOT_TARGET_ADMISSION\n";
