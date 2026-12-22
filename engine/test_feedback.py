"""Exercise the feedback client without writing real feedback or uploading files."""
import io
import json
import threading
import time
import unittest
import uuid
from datetime import datetime, timezone
from unittest.mock import patch

from PIL import Image, PngImagePlugin

from portable import feedback as fb

TOKEN = 'https://api.feiwenchao.com/api/telemetry/v1/oss_token'
SUBMIT = 'https://api.feiwenchao.com/api/telemetry/v1/feedback/submit'
BUCKET = 'https://star-raft.oss-cn-hangzhou.aliyuncs.com'
RECEIPT = 'f0e4b8bd-6622-4180-b1cb-b324194bd39a'


def image_bytes(fmt='PNG', **options):
    buf = io.BytesIO()
    Image.new('RGB', (40, 24), 'red').save(buf, format=fmt, **options)
    return buf.getvalue()


def reply(**data):
    return 200, None, json.dumps(dict(code=0, message='ok', data=data)).encode()


def form():
    def expires(seconds):
        return datetime.fromtimestamp(time.time()+seconds, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

    return dict(upload_url=BUCKET, upload_id=str(uuid.uuid4()), expires_at=expires(300),
                bind_expires_at=expires(2100), fields={'key': 'incoming/feedback_screenshot/test.png',
                'Content-Type': 'image/png', 'Cache-Control': 'no-store', 'success_action_status': '201',
                'x-oss-forbid-overwrite': 'true', 'x-oss-signature-version': 'OSS4-HMAC-SHA256',
                'x-oss-credential': 'example', 'x-oss-date': '20261221T040000Z',
                'x-oss-security-token': 'temporary-only', 'policy': 'sample-policy', 'x-oss-signature': 'test'})


class FeedbackTests(unittest.TestCase):
    def setUp(self):
        self.image = fb.prepare_image(image_bytes())

    @patch('http.client.HTTPSConnection')
    def test_default_transport_posts_text_and_reads_receipt(self, connect):
        response = connect.return_value.getresponse.return_value
        response.status, _, response.read.return_value = reply(feedback_id=RECEIPT)
        item = fb.Submission(fb.Draft(content='建议保留上次的工作区'))
        connect.assert_not_called()
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(connect.call_count, 1)
        self.assertEqual(connect.call_args.args, ('api.feiwenchao.com',))
        method, path, body, headers = connect.return_value.request.call_args.args
        self.assertEqual((method, path), ('POST', '/api/telemetry/v1/feedback/submit'))
        self.assertEqual(headers['Content-Type'], 'application/json')
        self.assertEqual(json.loads(body), dict(app_id='star-raft', request_id=item.request_id,
                                                content='建议保留上次的工作区'))

    @patch('http.client.HTTPSConnection')
    def test_default_transport_uploads_on_submit_and_reuses_receipt(self, connect):
        item = fb.Submission(fb.Draft(images=(self.image,)))
        connect.assert_not_called()
        grant = form()
        response = connect.return_value.getresponse.return_value
        response.status = 200
        response.read.side_effect = [reply(uploads=[grant])[2], reply(feedback_id=RECEIPT)[2]]
        upload = unittest.mock.Mock(status=201)
        connect.return_value.getresponse.side_effect = [response, upload, response]
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual([call.args[0] for call in connect.call_args_list],
                         ['api.feiwenchao.com', 'star-raft.oss-cn-hangzhou.aliyuncs.com', 'api.feiwenchao.com'])
        requests = [call.args for call in connect.return_value.request.call_args_list]
        self.assertEqual([args[:2] for args in requests],
                         [('POST', '/api/telemetry/v1/oss_token'), ('POST', '/'),
                          ('POST', '/api/telemetry/v1/feedback/submit')])
        self.assertIn(self.image.data, requests[1][2])
        self.assertEqual(json.loads(requests[2][2]), dict(app_id='star-raft', request_id=item.request_id,
                                                          upload_ids=[grant['upload_id']]))
        self.assertGreater(connect.call_args.kwargs['timeout'], 45)

    def test_validate_text_and_email(self):
        for args in ({}, {'content': ' \t\n '}, {'content': '好' * 2001}, {'content': 'a\x00b'},
                     {'content': 'a\x7fb'}, {'content': 'ok', 'email': 'a@x.test,b@y.test'},
                     {'content': 'ok', 'email': 'a\nb@example.com'}, {'content': 'ok', 'email': 'x' * 255},
                     {'content': 'ok', 'category': 'debug'}, {'images': (self.image,) * 4}):
            with self.subTest(args=list(args)), self.assertRaises(fb.FeedbackError):
                fb.Draft(**args)
        self.assertEqual(fb.Draft(content='👍' * 2000).content, '👍' * 2000)
        self.assertEqual(fb.Draft(content='ok', email='你好@例子.中国').email, '你好@例子.中国')
        for email in ('a@example.test', 'a@host.123', 'a@local.invalid', 'a@' + 'x' * 64 + '.cn',
                      '\ud800@example.com'):
            with self.assertRaises(fb.FeedbackError):
                fb.Draft(content='ok', email=email)
        self.assertEqual(fb.Draft(content='a\r\nb\rc').content, 'a\nb\nc')

    def test_image_decode_metadata_and_limits(self):
        metadata = PngImagePlugin.PngInfo()
        metadata.add_text('Comment', '/Users/secret')
        exif = Image.Exif()
        exif[0x112], exif[0x10e] = 6, '/Users/secret'
        for raw in (image_bytes(pnginfo=metadata), image_bytes('JPEG', exif=exif), image_bytes('WEBP')):
            prepared = fb.prepare_image(raw)
            self.assertNotIn(b'/Users/secret', prepared.data)
            with Image.open(io.BytesIO(prepared.data)) as result:
                self.assertEqual(result.size, (24, 40) if raw.startswith(b'\xff\xd8') else (40, 24))
                self.assertEqual(Image.MIME[result.format], prepared.content_type)
                self.assertFalse(result.getexif())
        buf = io.BytesIO()
        Image.new('L', (8193, 1)).save(buf, 'PNG')
        for raw in (b'not a png', image_bytes('GIF'), image_bytes()[:45], b'x' * (5242880 + 1),
                    buf.getvalue(), image_bytes(save_all=True, append_images=[Image.new('RGB', (40, 24))])):
            with self.assertRaises(fb.FeedbackError):
                fb.prepare_image(raw)

    def test_text_only_does_not_require_telemetry_or_oss(self):
        requests = []

        def send(url, data, mime):
            requests.append((url, data, mime))
            return reply(feedback_id=RECEIPT)

        item = fb.Submission(fb.Draft(content='想增加新功能', category='suggestion', email='  '), send=send)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(len(requests), 1)
        url, raw, mime = requests[0]
        self.assertEqual((url, mime), (SUBMIT, 'application/json'))
        body = json.loads(raw)
        rid = body.pop('request_id')
        self.assertEqual(str(uuid.UUID(rid, version=4)), rid)
        self.assertEqual(body, dict(app_id='star-raft', content='想增加新功能', category='suggestion'))

    def test_large_screenshot_has_bounded_views_and_no_hidden_pixels(self):
        buf = io.BytesIO()
        Image.new('RGBA', (2400, 1200), (40, 40, 40, 0)).save(buf, 'PNG')
        result = fb.prepare_image(buf.getvalue())
        for view, size in [(result.data, (2400, 1200)), (result.thumbnail, (128, 64)), (result.preview, (900, 450))]:
            with Image.open(io.BytesIO(view)) as decoded:
                self.assertEqual(decoded.size, size)
                self.assertEqual(decoded.getpixel((0, 0)), (255, 255, 255))

    def test_partial_upload_renews_only_failed_file_and_retries_same_body(self):
        forms, requests = [form() for _ in range(3)], []
        outcomes = [reply(uploads=forms[:2]), (201, None, b''), (403, None, b''),
                    reply(uploads=forms[2:]), (201, None, b''), TimeoutError(), (503, None, b''),
                    reply(feedback_id=RECEIPT)]

        def send(url, data, mime):
            requests.append((url, data, mime))
            response = outcomes.pop(0)
            if isinstance(response, Exception):
                raise response
            return response

        item = fb.Submission(fb.Draft(images=(self.image, self.image), content='问题', category='bug',
                                      email='user@example.com'), send=send)
        self.assertFalse(requests)
        with self.assertRaises(fb.FeedbackError):
            item.submit()
        self.assertEqual([r[0] for r in requests], [TOKEN, BUCKET, BUCKET])
        cancel = threading.Event()
        with patch.object(cancel, 'wait', return_value=False):
            self.assertEqual(item.submit(cancel=cancel), RECEIPT)
        self.assertEqual([r[0] for r in requests], [TOKEN, BUCKET, BUCKET, TOKEN, BUCKET, SUBMIT, SUBMIT, SUBMIT])
        first, second, final = [json.loads(requests[i][1]) for i in (0, 3, 5)]
        metadata = {'content_type': 'image/png', 'size': len(self.image.data)}
        rid = first['request_id']
        self.assertEqual(first, dict(app_id='star-raft', request_id=rid, scene='feedback_screenshot', files=[metadata]*2))
        self.assertEqual(second, dict(first, files=[metadata]))
        self.assertEqual(final, dict(app_id='star-raft', request_id=rid, category='bug', email='user@example.com',
                                     content='问题', upload_ids=[forms[0]['upload_id'], forms[2]['upload_id']]))
        self.assertEqual(len({r[1] for r in requests[5:]}), 1)
        for _, data, mime in [requests[i] for i in (1, 2, 4)]:
            boundary = mime.split('boundary=')[1].encode()
            self.assertIn(b'temporary-only', data)
            self.assertIn(b'name="Content-Type"\r\n\r\nimage/png', data)
            self.assertIn(b'name="file"; filename="screenshot"', data)
            self.assertTrue(data.endswith(self.image.data + b'\r\n--' + boundary + b'--\r\n'))
            self.assertNotIn(b'user@example.com', data)

    def test_image_only_recovers_receipt_without_resigning_after_uncertain_submit(self):
        upload, requests = form(), []
        responses = [reply(uploads=[upload]), (201, None, b''), (200, None, b'{}'), reply(feedback_id=RECEIPT)]

        def send(url, data, mime):
            requests.append((url, data))
            return responses.pop(0)

        item = fb.Submission(fb.Draft(images=(self.image,)), send=send)
        with self.assertRaises(fb.FeedbackError):
            item.submit()
        with patch('portable.feedback.time.time', return_value=time.time()+3600):
            self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual([r[0] for r in requests], [TOKEN, BUCKET, SUBMIT, SUBMIT])
        self.assertEqual(requests[2][1], requests[3][1])
        self.assertEqual(set(json.loads(requests[2][1])), {'app_id', 'request_id', 'upload_ids'})

    def test_rejected_renewal_keeps_earlier_successful_upload(self):
        a, b, c = form(), form(), form()
        responses = [reply(uploads=[a, b]), (201, None, b''), (403, None, b''), (422, None, b''),
                     reply(uploads=[c]), (201, None, b''), reply(feedback_id=RECEIPT)]
        requests = []

        def send(url, data, mime):
            if url != BUCKET:
                requests.append(json.loads(data))
            return responses.pop(0)

        item = fb.Submission(fb.Draft(images=(self.image, self.image)), send=send)
        for _ in range(2):
            with self.assertRaises(fb.FeedbackError):
                item.submit()
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual([len(x['files']) for x in requests[:-1]], [2, 1, 1])
        self.assertEqual(requests[-1]['upload_ids'], [a['upload_id'], c['upload_id']])

    def test_malformed_or_expired_grants_never_upload(self):
        for override in (dict(upload_url='http://example.test'), dict(upload_url='https://user:pw@example.com'),
                         dict(upload_url=BUCKET + '/?private'), dict(upload_id='bad'), dict(fields={}),
                         dict(upload_url='https://api.feiwenchao.com.'), dict(upload_url='https://127.0.0.1'),
                         dict(upload_url='https://other.oss-cn-hangzhou.aliyuncs.com'),
                         dict(upload_url=BUCKET + '.example.com'),
                         dict(expires_at=form()['expires_at'].replace('Z', '+00:00')),
                         dict(bind_expires_at=form()['bind_expires_at'].replace('Z', '+00:00')),
                         dict(expires_at='2020-01-01T00:00:00Z')):
            def send(url, data, mime):
                self.assertEqual(url, TOKEN)
                return reply(uploads=[dict(form(), **override)])
            with self.subTest(override=override), self.assertRaises(fb.FeedbackError):
                fb.Submission(fb.Draft(images=(self.image,)), send=send).submit()

    def test_entire_batch_is_checked_before_upload(self):
        first, last = form(), form()
        for other in (first, dict(last, fields=dict(last['fields'], FILE='unexpected')),
                      dict(last, expires_at='2020-01-01T00:00:00Z')):
            def send(url, data, mime):
                self.assertEqual(url, TOKEN)
                return reply(uploads=[first, other])
            with self.assertRaises(fb.FeedbackError):
                fb.Submission(fb.Draft(images=(self.image, self.image)), send=send).submit()

    def test_uncertain_submit_stays_locked_through_gateway_failure(self):
        responses = [(503, None, b''), (403, None, b''), (404, None, b''), reply(feedback_id=RECEIPT)]
        bodies = []

        def send(url, data, mime):
            bodies.append(data)
            return responses.pop(0)

        item = fb.Submission(fb.Draft(content='example'), send=send)
        cancel = threading.Event()
        with patch.object(cancel, 'wait', return_value=False):
            for _ in range(2):
                with self.assertRaises(fb.FeedbackError):
                    item.submit(cancel=cancel)
                self.assertIsNotNone(item.pending)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(len(bodies), 4)
        self.assertEqual(len(set(bodies)), 1)

    def test_definitive_rejection_allows_correction(self):
        item = fb.Submission(fb.Draft(content='example'), send=lambda *_: (422, None, b'{"code":10422}'))
        with self.assertRaises(fb.FeedbackError):
            item.submit()
        self.assertIsNone(item.pending)

    def test_correcting_422_keeps_request_and_only_uploads_replaced_image(self):
        a, b, c = form(), form(), form()
        responses = [reply(uploads=[a, b]), (201, None, b''), (201, None, b''), (422, None, b''),
                     reply(uploads=[c]), (201, None, b''), reply(feedback_id=RECEIPT)]
        calls = []

        def send(url, data, mime):
            if url != BUCKET:
                calls.append(json.loads(data))
            return responses.pop(0)

        old = fb.Draft(content='旧内容', images=(fb.prepare_image(image_bytes()), self.image))
        item = fb.Submission(old, send=send)
        with self.assertRaises(fb.FeedbackError):
            item.submit()
        revised = fb.Draft(content='新内容', images=(self.image, fb.prepare_image(image_bytes())))
        self.assertEqual(item.submit(draft=revised), RECEIPT)
        self.assertEqual(len(calls[2]['files']), 1)
        self.assertEqual({v['request_id'] for v in calls}, {item.request_id})
        self.assertEqual(calls[-1]['upload_ids'], [b['upload_id'], c['upload_id']])
        self.assertEqual(calls[-1]['content'], '新内容')

    def test_uncertain_then_422_still_replays_exact_submit_after_expiry(self):
        a = form()
        responses = [reply(uploads=[a]), (201, None, b''), (503, None, b''), (422, None, b''),
                     reply(feedback_id=RECEIPT)]
        calls = []

        def send(url, data, mime):
            calls.append((url, data))
            return responses.pop(0)

        item = fb.Submission(fb.Draft(images=(self.image,)), send=send)
        cancel = threading.Event()
        with patch.object(cancel, 'wait', return_value=False), self.assertRaises(fb.FeedbackError):
            item.submit(cancel=cancel)
        self.assertIsNotNone(item.pending)
        with patch('portable.feedback.time.time', return_value=time.time()+3600):
            self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual([c[0] for c in calls], [TOKEN, BUCKET, SUBMIT, SUBMIT, SUBMIT])
        self.assertEqual(len(set(calls[2:])), 1)

    def test_reserve_verification_time_and_renew_only_earliest_binding(self):
        a, b, c = form(), form(), form()
        responses = [reply(uploads=[a, b]), (201, None, b''), (201, None, b''), (422, None, b''),
                     reply(uploads=[c]), (201, None, b''), reply(feedback_id=RECEIPT)]
        calls = []

        def send(url, data, mime):
            if url != BUCKET:
                calls.append(json.loads(data))
            return responses.pop(0)

        item = fb.Submission(fb.Draft(images=(self.image, self.image)), send=send)
        with self.assertRaises(fb.FeedbackError):
            item.submit()
        item.uploaded[0] = (a['upload_id'], time.time() + 40)
        self.assertEqual(item.submit(), RECEIPT)
        self.assertEqual(len(calls[2]['files']), 1)
        self.assertEqual(calls[-1]['upload_ids'], [c['upload_id'], b['upload_id']])

    def test_rate_limit_and_cancel(self):
        attempts = []
        cancel = threading.Event()

        def send(url, data, mime):
            attempts.append(data)
            return 429, '90', b''

        def stop(delay):
            self.assertGreaterEqual(delay, 90)
            cancel.set()
            return True

        item = fb.Submission(fb.Draft(content='example'), send=send)
        with patch.object(cancel, 'wait', side_effect=stop), self.assertRaises(fb.FeedbackError):
            item.submit(cancel=cancel)
        self.assertEqual(len(attempts), 1)

    def test_conflict_is_terminal_and_server_detail_never_displayed(self):
        calls = []

        def send(url, data, mime):
            calls.append(url)
            return 409, None, b'{"code":10409,"message":"secret"}'

        item = fb.Submission(fb.Draft(content='example'), send=send)
        for _ in range(2):
            with self.assertRaises(fb.FeedbackError) as error:
                item.submit()
            self.assertNotIn('secret', str(error.exception))
        self.assertEqual(calls, [SUBMIT])
