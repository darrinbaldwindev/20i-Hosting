import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_ssh_wxr_intake as checker
from check_ssh_wxr_intake import assess, WP, CONTENT, LIMIT

def fixture():
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    for tag, value in (("title", "Software Savings Hub"),
                       ("link", "https://example.invalid/"), (WP + "wxr_version", "1.2")):
        ET.SubElement(channel, tag).text = value
    for n, kind in enumerate(("page", "post"), 1):
        item = ET.SubElement(channel, "item")
        for tag, value in (("title", "Synthetic"), (CONTENT + "encoded", '<p class="notice">Café &amp; tea</p>'),
                           (WP + "post_id", str(n)), (WP + "post_name", f"internal-ssh-item-{n}"),
                           (WP + "post_type", kind), (WP + "status", "draft"),
                           (WP + "comment_status", "closed"), (WP + "ping_status", "closed"),
                           (WP + "post_parent", "0")):
            ET.SubElement(item, tag).text = value
    return root

def encode(root):
    return ET.tostring(root, encoding="utf-8", xml_declaration=True)

def check(data, pages=1, posts=1, digest=None):
    return assess(data, digest or hashlib.sha256(data).hexdigest(), pages, posts)

class Intake(unittest.TestCase):
    def reject(self, data, code, **kwargs):
        result = check(data, **kwargs)
        self.assertEqual(result, {"result": "BLOCKED", "errors": [code], "upload_authorized": False})

    def changed(self, tag, value):
        root = fixture()
        root.find("./channel/item/" + tag).text = value
        return encode(root)

    def test_valid_inert_draft(self):
        self.assertEqual(check(encode(fixture())), {
            "result": "STRUCTURAL_CHECK_ONLY_NOT_AUTHORIZED", "errors": [],
            "pages": 1, "posts": 1, "upload_authorized": False})

    def test_hash(self):
        self.reject(encode(fixture()), "HASH_MISMATCH", digest="a"*64)

    def test_counts(self):
        self.reject(encode(fixture()), "ITEM_COUNT_MISMATCH", pages=2)
        self.reject(encode(fixture()), "TYPE_COUNT_MISMATCH", pages=2, posts=0)

    def test_status(self):
        self.reject(self.changed(WP+"status", "publish"), "POST_NOT_DRAFT")

    def test_types(self):
        self.reject(self.changed(WP+"post_type", "attachment"), "POST_TYPE_FORBIDDEN")

    def test_research_and_wrong_site_slug(self):
        for slug in ("internal-ssh-product-secret", "internal-ssh-deals", "other-site"):
            with self.subTest(slug=slug):
                self.reject(self.changed(WP+"post_name", slug), "SLUG_FORBIDDEN")

    def test_bare_product_slug_is_rejected(self):
        self.reject(self.changed(WP+"post_name", "internal-ssh-product"), "SLUG_FORBIDDEN")

    def test_reserved_research_route_descendants(self):
        for slug in ("internal-ssh-catalogue-preview", "internal-ssh-compare-research",
                     "internal-ssh-deals-preview"):
            with self.subTest(slug=slug):
                self.reject(self.changed(WP+"post_name", slug), "SLUG_FORBIDDEN")

    def test_editorial_productivity_slug_is_allowed(self):
        result = check(self.changed(WP+"post_name", "internal-ssh-productivity-guide"))
        self.assertEqual(result["result"], "STRUCTURAL_CHECK_ONLY_NOT_AUTHORIZED")
        self.assertFalse(result["upload_authorized"])

    def test_duplicate_field(self):
        root = fixture()
        ET.SubElement(root.find("./channel/item"), WP+"status").text = "draft"
        self.reject(encode(root), "FIELD_MISSING_OR_AMBIGUOUS")

    def test_duplicate_id(self):
        self.reject(self.changed(WP+"post_id", "2"), "DUPLICATE_ITEM")

    def test_duplicate_slug(self):
        self.reject(self.changed(WP+"post_name", "internal-ssh-item-2"), "DUPLICATE_ITEM")

    def test_metadata(self):
        root = fixture()
        ET.SubElement(root.find("./channel/item"), WP+"postmeta")
        self.reject(encode(root), "ITEM_FIELD_FORBIDDEN")

    def test_active_content(self):
        for html in ('<script>alert(1)</script>', '<a href="https://example.com">click</a>',
                     '<img src="https://example.com/a">', '<iframe></iframe>', '<form></form>'):
            with self.subTest(html=html):
                self.reject(self.changed(CONTENT+"encoded", html), "CONTENT_TAG_FORBIDDEN")

    def test_attributes(self):
        for html in ('<p onclick="alert(1)">x</p>', '<p style="color:red">x</p>'):
            self.reject(self.changed(CONTENT+"encoded", html), "CONTENT_ATTRIBUTE_FORBIDDEN")

    def test_wordpress_shortcodes_and_comments(self):
        self.reject(self.changed(CONTENT+"encoded", "<p>[gallery]</p>"), "CONTENT_AMBIGUOUS_MARKUP")
        self.reject(self.changed(CONTENT+"encoded", "<!-- wp:html --><p>x</p>"), "CONTENT_COMMENT_FORBIDDEN")

    def test_dtd_invalid_encoding_and_size(self):
        self.reject(b'<!DOCTYPE rss [<!ENTITY x "secret">]><rss/>', "XML_DTD_FORBIDDEN")
        self.reject(b'\xff', "INPUT_INVALID")
        self.reject(b' '* (LIMIT+1), "INPUT_SIZE_OR_TYPE")

    def test_closed_interactions(self):
        self.reject(self.changed(WP+"comment_status", "open"), "INTERACTION_NOT_CLOSED")
        self.reject(self.changed(WP+"ping_status", "open"), "INTERACTION_NOT_CLOSED")

    def test_site_and_parent(self):
        root = fixture()
        root.find("./channel/title").text = "Other site"
        self.reject(encode(root), "SITE_TITLE_MISMATCH")
        self.reject(self.changed(WP+"post_parent", "99"), "PARENT_FORBIDDEN")

    def test_cli_redacted(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "PRIVATE-SYNTHETIC.xml"
            data = self.changed(CONTENT+"encoded", '<script>PRIVATE-SYNTHETIC</script>')
            path.write_bytes(data)
            script = Path(__file__).resolve().parents[1] / "tools/check_ssh_wxr_intake.py"
            p = subprocess.run([sys.executable, str(script), str(path), "--sha256",
                                hashlib.sha256(data).hexdigest(), "--pages", "1", "--posts", "1"],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(p.returncode, 2, p.stderr)
            self.assertNotIn("PRIVATE-SYNTHETIC", p.stdout + p.stderr)
            self.assertIn("CONTENT_TAG_FORBIDDEN", p.stdout)


class ExpandedIntake(unittest.TestCase):
    def fixture(self):
        root = fixture()
        channel = root.find("channel")
        channel.find("title").text = "Software Savings Hub — internal editorial transfer"
        for tag, value in (
            ("description", "Draft-only editorial review content; not an installation or publication package."),
            ("language", "en"),
            (WP + "base_site_url", "https://example.invalid/"),
            (WP + "base_blog_url", "https://example.invalid/"),
        ):
            ET.SubElement(channel, tag).text = value
        template = channel.find("item")
        for item in channel.findall("item"):
            channel.remove(item)
        for n, slug in enumerate(checker.EXPANDED_SLUGS, 1):
            item = ET.fromstring(ET.tostring(template))
            item.find(WP+"post_id").text = str(n)
            item.find(WP+"post_name").text = slug
            item.find(WP+"post_type").text = "post" if n <= 21 else "page"
            ET.SubElement(item, WP+"is_sticky").text = "0"
            channel.append(item)
        return root

    def synthetic_check(self, root):
        # Synthetic-only seam; production CLI has no pin override.
        data = encode(root)
        digest = hashlib.sha256(data).hexdigest()
        blob = hashlib.sha1(b"blob " + str(len(data)).encode() + bytes([0]) + data,
                            usedforsecurity=False).hexdigest()
        with mock.patch.object(checker, "EXPANDED_SHA256", digest):
            with mock.patch.object(checker, "EXPANDED_BLOB", blob):
                return checker.assess_expanded(data, digest, 5, 21)

    def test_expanded_shape_and_hold_flags(self):
        r = self.synthetic_check(self.fixture())
        self.assertEqual(r["result"], "STRUCTURAL_CHECK_ONLY_NOT_AUTHORIZED")
        self.assertEqual((r["pages"], r["posts"]), (5, 21))
        self.assertFalse(r["upload_authorized"])
        self.assertFalse(r["target_inventory_verified"])
        self.assertFalse(r["rollback_verified"])

    def test_production_pins_reject_alternate_bytes(self):
        data = encode(self.fixture())
        self.assertEqual(checker.assess_expanded(data, hashlib.sha256(data).hexdigest(), 5, 21)["errors"],
                         ["EXPANDED_HASH_MISMATCH"])

    def test_wrong_counts(self):
        data = encode(self.fixture())
        self.assertEqual(checker.assess_expanded(data, hashlib.sha256(data).hexdigest(), 1, 7)["errors"],
                         ["EXPANDED_COUNTS_REQUIRED"])

    def test_expanded_schema_negatives(self):
        for tag, value, code in (
            ("title", "Wrong title", "SITE_TITLE_MISMATCH"),
            ("language", "xx", "EXPANDED_METADATA_MISMATCH"),
            (WP+"base_blog_url", "https://other.invalid/", "EXPANDED_METADATA_MISMATCH"),
        ):
            with self.subTest(tag=tag):
                root = self.fixture()
                root.find("channel/"+tag).text = value
                self.assertEqual(self.synthetic_check(root)["errors"], [code])

    def test_item_negatives(self):
        for tag, value, code in (
            (WP+"post_id", "31", "EXPANDED_IDENTITY_MISMATCH"),
            (WP+"post_name", checker.EXPANDED_SLUGS[1], "EXPANDED_IDENTITY_MISMATCH"),
            (WP+"post_type", "page", "EXPANDED_IDENTITY_MISMATCH"),
            (WP+"is_sticky", "1", "STICKY_FORBIDDEN"),
            (WP+"status", "publish", "POST_NOT_DRAFT"),
            (WP+"post_parent", "1", "PARENT_FORBIDDEN"),
            (WP+"ping_status", "open", "INTERACTION_NOT_CLOSED"),
            (CONTENT+"encoded", "<script>bad</script>", "CONTENT_TAG_FORBIDDEN"),
        ):
            with self.subTest(tag=tag):
                root = self.fixture()
                root.find("channel/item/"+tag).text = value
                self.assertEqual(self.synthetic_check(root)["errors"], [code])

    def test_unknown_and_duplicate_fields(self):
        for tag, value, code in (
            (WP+"postmeta", "x", "ITEM_FIELD_FORBIDDEN"),
            (WP+"is_sticky", "0", "FIELD_MISSING_OR_AMBIGUOUS"),
        ):
            with self.subTest(tag=tag):
                root = self.fixture()
                ET.SubElement(root.find("channel/item"), tag).text = value
                self.assertEqual(self.synthetic_check(root)["errors"], [code])

    def test_legacy_mode_rejects_expanded(self):
        self.assertEqual(check(encode(self.fixture()), pages=5, posts=21)["errors"],
                         ["SITE_TITLE_MISMATCH"])


    def invoke_expanded(self, data, *, synthetic_pins=False, pages=5, posts=21,
                        digest=None, blob_override=None, missing=False):
        # No production pin override, environment switch, or private source.
        # The success seam lives exclusively in this synthetic test subprocess.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "PRIVATE-SYNTHETIC-EXPANDED.xml"
            if not missing:
                path.write_bytes(data)
            script = Path(checker.__file__).resolve()
            actual_digest = hashlib.sha256(data).hexdigest()
            blob = hashlib.sha1(b"blob " + str(len(data)).encode("ascii") + bytes([0]) + data,
                                usedforsecurity=False).hexdigest()
            args = [str(path), "--sha256", digest or actual_digest,
                    "--pages", str(pages), "--posts", str(posts),
                    "--expanded-clean-target"]
            if synthetic_pins:
                wrapper = (
                    "import sys; sys.path.insert(0, sys.argv[1]); "
                    "import check_ssh_wxr_intake as c; "
                    "c.EXPANDED_SHA256 = sys.argv[2]; c.EXPANDED_BLOB = sys.argv[3]; "
                    "sys.argv = [c.__file__, *sys.argv[4:]]; raise SystemExit(c.main())"
                )
                command = [sys.executable, "-c", wrapper, str(script.parent),
                           actual_digest, blob_override or blob, *args]
            else:
                command = [sys.executable, str(script), *args]
            p = subprocess.run(command, capture_output=True, text=True, timeout=10)
            self.assertEqual(p.stderr, "")
            self.assertNotIn("PRIVATE-SYNTHETIC", p.stdout + p.stderr)
            import json
            return p.returncode, json.loads(p.stdout)

    def test_expanded_cli_real_production_pins_reject_synthetic(self):
        self.assertEqual(self.invoke_expanded(encode(self.fixture())),
                         (2, {"result": "BLOCKED", "errors": ["EXPANDED_HASH_MISMATCH"],
                              "upload_authorized": False}))

    def test_expanded_cli_wrong_counts_and_unreadable(self):
        data = encode(self.fixture())
        for options, code in (({"pages": 4}, "EXPANDED_COUNTS_REQUIRED"),
                              ({"missing": True}, "INPUT_UNREADABLE"),
                              ({"digest": "invalid"}, "EXPECTED_HASH_INVALID")):
            with self.subTest(code=code):
                self.assertEqual(self.invoke_expanded(data, **options),
                                 (2, {"result": "BLOCKED", "errors": [code],
                                      "upload_authorized": False}))

    def test_expanded_cli_synthetic_success_wire_contract(self):
        self.assertEqual(self.invoke_expanded(encode(self.fixture()), synthetic_pins=True),
                         (0, {"result": "STRUCTURAL_CHECK_ONLY_NOT_AUTHORIZED",
                              "errors": [], "pages": 5, "posts": 21,
                              "upload_authorized": False,
                              "profile": "EXPANDED_CLEAN_TARGET_OFFLINE_ONLY",
                              "target_inventory_verified": False, "rollback_verified": False}))

    def test_expanded_cli_synthetic_pin_and_content_fail_closed(self):
        root = self.fixture()
        root.find("channel/item/"+CONTENT+"encoded").text = "<script>PRIVATE-SYNTHETIC</script>"
        for data, options, code in (
            (encode(self.fixture()), {"blob_override": "0"*40}, "EXPANDED_BLOB_MISMATCH"),
            (encode(root), {}, "CONTENT_TAG_FORBIDDEN"),
        ):
            with self.subTest(code=code):
                self.assertEqual(self.invoke_expanded(data, synthetic_pins=True, **options),
                                 (2, {"result": "BLOCKED", "errors": [code],
                                      "upload_authorized": False}))


if __name__ == "__main__":
    unittest.main()
