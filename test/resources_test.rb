# frozen_string_literal: true

require_relative "test_helper"

class ResourcesTest < Minitest::Test
  include Support

  P12 = "\x30\x82\x01\x02".b

  def test_sends_an_empty_object_to_complete_an_onboarding_without_a_body
    api = fake_api(json_response({}), json_response({}))
    api.client.issuer_onboardings.complete(ID)
    api.client.issuer_onboardings.complete(ID, { legalName: "X" })
    assert_equal ["{}", '{"legalName":"X"}'], api.sent.map(&:content)
  end

  def test_rotates_a_secret_without_a_body_unless_one_is_given
    api = fake_api(json_response({}), json_response({}))
    api.client.webhook_endpoints.rotate_secret(ID)
    api.client.webhook_endpoints.rotate_secret(ID, { previousSecretExpiresInHours: 0 })
    assert_nil api.sent[0].content
    assert_equal '{"previousSecretExpiresInHours":0}', api.sent[1].content
  end

  def test_always_sends_an_empty_object_to_email_a_document
    api = fake_api(json_response(document_body))
    api.client.documents.send_email(ID)
    assert_equal "{}", api.sent.first.content
  end

  # The API gives a last payment that leaves out its amount the rest of the total: the types allow
  # it, and the body goes out without the key.
  def test_sends_a_last_payment_without_its_amount
    api = fake_api(json_response(document_body), json_response(document_body))
    payments = [{ method: "credit_card", amount: "10.00" }, { method: "cash" }]
    api.client.invoices.create({ issuerId: ID, payments: })
    api.client.withholdings.create({ issuerId: ID, supportingDocuments: [{ payments: [{ method: "cash" }] }] })
    assert_equal %({"issuerId":"#{ID}","payments":[{"method":"credit_card","amount":"10.00"},{"method":"cash"}]}),
                 api.sent[0].content
    assert_equal %({"issuerId":"#{ID}","supportingDocuments":[{"payments":[{"method":"cash"}]}]}), api.sent[1].content
    assert typed?(payments, "::Array[::Flashpi::Types::document_payment]")
    assert typed?([{ method: "cash" }], "::Array[::Flashpi::Types::withholding_payment]")
    refute typed?([{ amount: "10.00" }], "::Array[::Flashpi::Types::document_payment]")
  end

  # Every certificate carries `warnings`, empty when there are none: a test certificate that is not
  # for the issuer's RUC is accepted with `ruc_mismatch`.
  def test_reads_the_warnings_of_a_certificate
    warning = { code: "ruc_mismatch", message: "This certificate is not for the issuer's RUC" }
    api = fake_api(json_response(certificate_body([warning])), page([certificate_body([])]))
    certificate = api.client.issuers.certificates.get(ID, OTHER_ID)
    assert_equal [warning], certificate[:warnings]
    assert_empty api.client.issuers.certificates.list(ID).first[:warnings]
    assert typed?(certificate, "::Flashpi::Types::certificate")
    refute typed?(certificate.except(:warnings), "::Flashpi::Types::certificate")
    refute typed?([{ code: "expired", message: "x" }], "::Array[::Flashpi::Types::certificate_warning]")
  end

  # The holder's company is `companyName`, never the CA's own name that some CAs write in the subject's
  # O (`organization`). Both new fields are null when the certificate states none (a natural person).
  def test_reads_the_company_and_job_title_of_an_onboarding_holder
    company = { commonName: "MARIA JOSE PEREZ LOPEZ", organization: "SECURITY DATA S.A. 2",
                companyName: "SUPERMERCADOS LA PRADERA S.A.", jobTitle: "REPRESENTANTE LEGAL" }
    person = { commonName: "JUAN CARLOS TORRES VERA", organization: nil, companyName: nil, jobTitle: nil }
    api = fake_api(json_response(onboarding_body(company)), json_response(onboarding_body(person)))
    onboarding = api.client.issuer_onboardings.create({ file: P12, password: "x" })
    holder = onboarding.dig(:certificate, :holder)
    assert_equal "SUPERMERCADOS LA PRADERA S.A.", holder[:companyName]
    assert_equal "REPRESENTANTE LEGAL", holder[:jobTitle]
    assert_equal "SECURITY DATA S.A. 2", holder[:organization]
    assert_equal person, api.client.issuer_onboardings.get(ID).dig(:certificate, :holder)
    assert typed?(onboarding, "::Flashpi::Types::issuer_onboarding")
    assert typed?(person, "::Flashpi::Types::issuer_onboarding_holder")
    refute typed?(company.merge(companyName: 1), "::Flashpi::Types::issuer_onboarding_holder")
    refute typed?(company.merge(jobTitle: 1), "::Flashpi::Types::issuer_onboarding_holder")
  end

  # A deleted certificate keeps its public data, with status `deleted` and `deletedAt`.
  def test_deletes_a_certificate_and_returns_it
    deleted = certificate_body([]).merge(status: "deleted", usable: false, deletedAt: "2026-12-02T15:00:00.000Z")
    api = fake_api(json_response(deleted), json_response(deleted))
    certificate = api.client.issuers.certificates.delete(ID, OTHER_ID)
    attempt = api.sent.first
    assert_equal [:delete, "/v1/issuers/#{ID}/certificates/#{OTHER_ID}"], [attempt.http_method, attempt.target]
    assert_nil attempt.content
    refute attempt.headers.key?("idempotency-key")
    assert_equal "deleted", certificate[:status]
    assert_equal "2026-12-02T15:00:00.000Z", certificate[:deletedAt]
    assert typed?(certificate, "::Flashpi::Types::certificate")
    result = api.client.issuers.certificates.with_response.delete(ID, OTHER_ID)
    assert_equal [200, deleted], [result.status, result.data]
    assert_nil certificate_body([])[:deletedAt]
    assert typed?(certificate_body([]), "::Flashpi::Types::certificate")
    refute typed?(certificate_body([]).merge(deletedAt: 1), "::Flashpi::Types::certificate")
    refute typed?("removed", "::Flashpi::Types::certificate_status")
  end

  def test_does_not_retry_a_certificate_in_use
    api = fake_api(problem(409, "certificate_in_use"))
    error = assert_raises(Flashpi::ConflictError) { api.client.issuers.certificates.delete(ID, OTHER_ID) }
    assert_equal "certificate_in_use", error.code
    assert_equal 1, api.sent.size
    test_key = fake_api(problem(403, "live_key_required"))
    assert_raises(Flashpi::PermissionDeniedError) { test_key.client.issuers.certificates.delete(ID, OTHER_ID) }
    assert_equal 1, test_key.sent.size
  end

  # Issuing is refused before numbering when the issuer has no certificate that can sign.
  def test_does_not_retry_an_issue_without_a_certificate_that_can_sign
    %w[certificate_required certificate_expired certificate_not_yet_valid certificate_blocked
       certificate_revoked].each do |code|
      api = fake_api(problem(409, code))
      error = assert_raises(Flashpi::ConflictError) { api.client.invoices.create({ issuerId: ID }) }
      assert_equal [409, code], [error.status, error.code]
      assert_equal 1, api.sent.size
    end
  end

  # An income tax code with one percentage in the Catálogo ATS takes it when the request leaves rate out.
  def test_an_income_tax_withholding_may_leave_its_rate_out
    line = { tax: "income_tax", code: "312", taxableBase: "1000.00" }
    assert typed?(line, "::Flashpi::Types::withholding")
    api = fake_api(json_response(document_body))
    api.client.withholdings.create({ issuerId: ID, supportingDocuments: [{ withholdings: [line] }] })
    assert_equal({ issuerId: ID, supportingDocuments: [{ withholdings: [line] }] }, sent_json(api.sent.first))
  end

  # A 503 `service_unavailable`: the certificate is deleted, but its erasure must finish. Deleting it
  # again finishes it, and the SDK's retry does.
  def test_deletes_a_certificate_again_after_a_503
    deleted = certificate_body([]).merge(status: "deleted", usable: false, deletedAt: "2026-12-02T15:00:00.000Z")
    api = fake_api(problem(503, "service_unavailable"), json_response(deleted))
    assert_equal deleted, api.client.issuers.certificates.delete(ID, OTHER_ID)
    assert_equal %i[delete delete], api.sent.map(&:http_method)
  end

  # Deleting a deleted certificate answers it again, so a 404 on a retry is a certificate that does
  # not exist, not one an earlier attempt deleted.
  def test_raises_a_certificate_404_even_on_a_retry
    api = fake_api(network_error("socket hang up"), problem(404, "not_found"))
    assert_raises(Flashpi::NotFoundError) { api.client.issuers.certificates.delete(ID, OTHER_ID) }
    assert_equal 2, api.sent.size
  end

  # Only the first response of the creation has `url`: Flashpi does not keep it.
  def test_creates_a_certificate_upload_link_with_its_url
    api = fake_api(json_response(upload_link_body, 201), json_response(upload_link_body, 201))
    link = api.client.issuers.certificate_upload_links.create(ID)
    attempt = api.sent.first
    assert_equal [:post, "/v1/issuers/#{ID}/certificate-upload-links"], [attempt.http_method, attempt.target]
    assert_nil attempt.content
    refute_nil attempt.headers["idempotency-key"]
    assert_equal "https://flashpi.com.ec/app/certificate-upload#token=t0k3n", link[:url]
    assert typed?(link, "::Flashpi::Types::certificate_upload_link")
    refute typed?(link.merge(url: 1), "::Flashpi::Types::certificate_upload_link")
    refute typed?(link.except(:attemptsLeft), "::Flashpi::Types::certificate_upload_link")
    result = api.client.issuers.certificate_upload_links.with_response.create(ID, idempotency_key: "link-1")
    assert_equal [201, upload_link_body], [result.status, result.data]
    assert_equal "link-1", api.sent.last.headers["idempotency-key"]
  end

  # The retry sends the same Idempotency-Key, so it answers the same link, without its url.
  def test_a_certificate_upload_link_has_no_url_when_the_first_response_was_lost
    [network_error("socket hang up"), raw(503)].each do |lost|
      api = fake_api(lost, json_response(upload_link_body.merge(url: nil), 201))
      link = api.client.issuers.certificate_upload_links.create(ID)
      assert_equal OTHER_ID, link[:id]
      assert_includes link, :url
      assert_nil link[:url]
      assert_equal %i[post post], api.sent.map(&:http_method)
      assert_equal 1, api.sent.map { |attempt| attempt.headers["idempotency-key"] }.uniq.size
      assert typed?(link, "::Flashpi::Types::certificate_upload_link")
    end
  end

  def test_reads_the_authorization_of_a_used_certificate_upload_link
    authorization = { acceptedAt: "2026-12-31T10:00:00.000Z", version: "2026-12-30",
                      text: "Autorizo a Ofertas S.A. a guardar esta firma.", ipAddress: "203.0.113.7" }
    used = upload_link_body.merge(url: nil, status: "used", certificateId: ID, authorization:,
                                  usedAt: "2026-12-31T10:00:09.000Z")
    api = fake_api(json_response(used))
    link = api.client.issuers.certificate_upload_links.get(ID, OTHER_ID)
    attempt = api.sent.first
    assert_equal [:get, "/v1/issuers/#{ID}/certificate-upload-links/#{OTHER_ID}"], [attempt.http_method, attempt.target]
    assert_equal ["used", ID, authorization], link.values_at(:status, :certificateId, :authorization)
    assert typed?(link, "::Flashpi::Types::certificate_upload_link")
    assert typed?(authorization.merge(ipAddress: nil), "::Flashpi::Types::certificate_upload_authorization")
    refute typed?(authorization.except(:text), "::Flashpi::Types::certificate_upload_authorization")
  end

  def test_lists_the_certificate_upload_links_of_an_issuer_across_pages
    api = fake_api(page([upload_link_body.merge(id: "lnk_2", url: nil)], "cur_2"),
                   page([upload_link_body.merge(id: "lnk_1", url: nil, status: "expired")]))
    links = api.client.issuers.certificate_upload_links.list(ID, { limit: 1 })
    assert_equal(%w[lnk_2 lnk_1], links.map { |link| link[:id] })
    assert_equal ["/v1/issuers/#{ID}/certificate-upload-links?limit=1",
                  "/v1/issuers/#{ID}/certificate-upload-links?limit=1&cursor=cur_2"], api.sent.map(&:target)
    assert typed?({ limit: 20, cursor: "c" }, "::Flashpi::Types::certificate_upload_link_list_params")
  end

  def test_revokes_a_certificate_upload_link_and_returns_it
    revoked = upload_link_body.merge(url: nil, status: "revoked", revokedAt: "2026-12-30T16:00:00.000Z")
    api = fake_api(json_response(revoked))
    link = api.client.issuers.certificate_upload_links.revoke(ID, OTHER_ID)
    attempt = api.sent.first
    assert_equal [:delete, "/v1/issuers/#{ID}/certificate-upload-links/#{OTHER_ID}"],
                 [attempt.http_method, attempt.target]
    assert_nil attempt.content
    refute attempt.headers.key?("idempotency-key")
    assert_equal revoked, link
    assert typed?(%w[active verifying used expired revoked attempts_exhausted],
                  "::Array[::Flashpi::Types::certificate_upload_link_status]")
    refute typed?("deleted", "::Flashpi::Types::certificate_upload_link_status")
  end

  def test_creates_an_export_with_an_idempotency_key_its_retry_repeats
    body = { issuerId: ID, issueDateFrom: "2026-11-01", issueDateTo: "2026-11-30" }
    api = fake_api(network_error, json_response(export_body, 202))
    export = api.client.exports.create(body)
    assert_equal(%i[post post], api.sent.map(&:http_method))
    assert_equal(["/v1/exports"] * 2, api.sent.map(&:target))
    assert_equal JSON.generate(body), api.sent[0].content
    assert_equal "application/json", api.sent[0].headers["content-type"]
    key = api.sent[0].headers["idempotency-key"]
    refute_nil key
    assert_equal key, api.sent[1].headers["idempotency-key"]
    assert_equal export_body, export
    assert typed?(body, "::Flashpi::Types::create_export")
    refute typed?(body.except(:issueDateTo), "::Flashpi::Types::create_export")
    mine = fake_api(json_response(export_body, 202))
    result = mine.client.exports.with_response.create(body, idempotency_key: "export-2026-11")
    assert_equal [202, export_body], [result.status, result.data]
    assert_equal "export-2026-11", mine.sent.first.headers["idempotency-key"]
  end

  # An export starts with its counts, dates and failure null; once completed they are set.
  def test_reads_an_export_with_its_nulls
    completed = export_body.merge(status: "completed", documentCount: 124, processedCount: 124, xmlCount: 118,
                                  pdfCount: 117, sizeBytes: 3_481_920, startedAt: "2026-12-02T15:04:12.000Z",
                                  completedAt: "2026-12-02T15:05:40.000Z", expiresAt: "2026-12-09T15:05:40.000Z")
    failed = export_body.merge(status: "failed", documentCount: 3, processedCount: 1, failureCode: "build_failed",
                               startedAt: "2026-12-02T15:04:12.000Z")
    api = fake_api(json_response(export_body), json_response(completed), json_response(failed))
    queued = api.client.exports.get(OTHER_ID)
    assert_equal [:get, "/v1/exports/#{OTHER_ID}"], [api.sent[0].http_method, api.sent[0].target]
    assert_nil api.sent[0].content
    refute api.sent[0].headers.key?("idempotency-key")
    %i[documentCount xmlCount pdfCount sizeBytes failureCode startedAt completedAt expiresAt].each do |name|
      assert_includes queued, name
      assert_nil queued[name], name
    end
    assert_equal 0, queued[:processedCount]
    assert_equal 3_481_920, api.client.exports.get(OTHER_ID)[:sizeBytes]
    assert_equal "build_failed", api.client.exports.get(OTHER_ID)[:failureCode]
    [export_body, completed, failed].each { |export| assert typed?(export, "::Flashpi::Types::export") }
    refute typed?(export_body.except(:processedCount), "::Flashpi::Types::export")
    refute typed?(export_body.merge(environment: "sandbox"), "::Flashpi::Types::export")
    assert typed?(%w[queued processing completed failed expired], "::Array[::Flashpi::Types::export_status]")
  end

  # A status this gem does not know yet reads as the API sent it: models are the API's hashes.
  def test_reads_an_export_in_a_status_it_does_not_know
    api = fake_api(json_response(export_body.merge(status: "archived")))
    assert_equal "archived", api.client.exports.get(OTHER_ID)[:status]
    refute typed?("archived", "::Flashpi::Types::export_status")
  end

  def test_lists_exports_by_issuer_and_status_across_pages
    first = export_body.merge(id: "exp_1")
    api = fake_api(page([first], "cur_2"), page([export_body.merge(id: "exp_2", status: "expired")]))
    exports = api.client.exports.list({ issuerId: ID, status: "expired", limit: 1 })
    assert_equal(%w[exp_1 exp_2], exports.map { |export| export[:id] })
    assert_equal ["/v1/exports?issuerId=#{ID}&status=expired&limit=1",
                  "/v1/exports?issuerId=#{ID}&status=expired&limit=1&cursor=cur_2"], api.sent.map(&:target)
    assert_equal([[first], true, "cur_2"], [exports.data, exports.has_more?, exports.next_cursor])
    assert typed?({ issuerId: ID, status: "failed", limit: 20, cursor: "c" }, "::Flashpi::Types::export_list_params")
    refute typed?("done", "::Flashpi::Types::exports_list_query_status")
    everything = fake_api(page([]))
    everything.client.exports.list
    assert_equal "/v1/exports", everything.sent.first.target
  end

  # The link only: the ZIP comes straight from storage, fetched without the API key.
  def test_gets_the_download_link_of_an_export
    link = { url: "https://flashpi-exports.s3.us-east-1.amazonaws.com/live/x.zip?X-Amz-Signature=abc",
             expiresAt: "2026-12-02T15:14:02.000Z", filename: "flashpi-export-1790012345001-2026-11-01-2026-11-30.zip" }
    api = fake_api(json_response(link), json_response(link))
    assert_equal link, api.client.exports.download_link(OTHER_ID)
    attempt = api.sent.first
    assert_equal [:get, "/v1/exports/#{OTHER_ID}/download"], [attempt.http_method, attempt.target]
    refute attempt.headers.key?("idempotency-key")
    assert_equal "req_123", api.client.exports.with_response.download_link(OTHER_ID).request_id
    assert_equal 2, api.sent.size
    assert typed?(link, "::Flashpi::Types::export_download")
    refute typed?(link.except(:url), "::Flashpi::Types::export_download")
  end

  def test_raises_the_errors_of_exports_without_retrying_them
    busy = fake_api(problem(409, "export_in_progress"))
    error = assert_raises(Flashpi::ConflictError) do
      busy.client.exports.create({ issuerId: ID, issueDateFrom: "2026-11-01", issueDateTo: "2026-11-30" })
    end
    assert_equal "export_in_progress", error.code
    assert_equal busy.sent.first.headers["idempotency-key"], error.idempotency_key
    not_ready = fake_api(problem(409, "export_not_ready"))
    error = assert_raises(Flashpi::ConflictError) { not_ready.client.exports.download_link(OTHER_ID) }
    assert_equal "export_not_ready", error.code
    expired = fake_api(problem(410, "export_expired"))
    error = assert_raises(Flashpi::APIError) { expired.client.exports.download_link(OTHER_ID) }
    assert_instance_of Flashpi::APIError, error
    assert_equal [410, "export_expired"], [error.status, error.code]
    [busy, not_ready, expired].each { |api| assert_equal 1, api.sent.size }
  end

  def test_sends_the_same_multipart_body_on_every_attempt
    api = fake_api(network_error, json_response({ id: "onb" }))
    file = StringIO.new(P12)
    assert_equal "onb", api.client.issuer_onboardings.create({ "file" => file, "password" => "x" })[:id]
    assert_equal 2, api.sent.size
    assert_equal api.sent[0].content, api.sent[1].content
    assert_equal api.sent[0].headers["content-type"], api.sent[1].headers["content-type"]
    assert_includes api.sent[0].content, "filename=\"certificate.p12\""
  end

  def test_reads_a_certificate_from_bytes_or_an_io_in_pieces
    form = Flashpi::Internal::Multipart.certificate({ file: P12, password: "x", filename: "firma.p12" })
    assert_includes form.content, "filename=\"firma.p12\"\r\nContent-Type: application/x-pkcs12\r\n\r\n#{P12}\r\n".b
    reader = Class.new do
      def initialize = @chunks = ["\x30".b, "\x82".b, ""]
      def read(_length) = @chunks.shift
    end
    assert_includes Flashpi::Internal::Multipart.certificate({ file: reader.new, password: "x" }).content,
                    "\x30\x82\r\n".b
    exact = "a" * Flashpi::Internal::Multipart::MAX_CERTIFICATE_BYTES
    Flashpi::Internal::Multipart.certificate({ file: StringIO.new(exact), password: "x" })
  end

  def test_refuses_a_bad_certificate_upload_before_sending
    api = fake_api
    big = StringIO.new("a" * (Flashpi::Internal::Multipart::MAX_CERTIFICATE_BYTES + 10))
    [[{ file: "", password: "x" }, Flashpi::Error], [{ file: big, password: "x" }, Flashpi::Error],
     [{ file: P12, password: nil }, Flashpi::Error], [{ file: P12 }, Flashpi::Error],
     [{ file: P12, password: "x", filename: :f }, TypeError], [{ file: 42, password: "x" }, TypeError],
     [{ file: Object.new.tap { |io| io.define_singleton_method(:read) { |_| 42 } }, password: "x" }, TypeError],
     [P12, TypeError]].each do |upload, error|
      assert_raises(error, upload.inspect) { api.client.issuers.certificates.upload(ID, upload) }
    end
    assert_empty api.sent
    message = assert_raises(Flashpi::Error) do
      api.client.issuer_onboardings.create({ file: big.tap(&:rewind), password: "x" })
    end.message
    assert_equal "The certificate file has more than 1048576 bytes, the most the API accepts", message
    assert_operator big.pos, :<=, Flashpi::Internal::Multipart::MAX_CERTIFICATE_BYTES + 1
  end

  def test_sends_the_password_and_the_file_name_as_utf8
    form = Flashpi::Internal::Multipart.certificate({ file: P12, password: "contraseña".encode("ISO-8859-1"),
                                                      filename: "firma ñ.p12".encode("ISO-8859-1") })
    assert_includes form.content, "\r\n\r\ncontraseña\r\n".b
    assert_includes form.content, "filename=\"firma ñ.p12\"".b
    assert_raises(ArgumentError) { Flashpi::Internal::Multipart.certificate({ file: P12, password: "ab\xff" }) }
    assert_raises(ArgumentError) { Flashpi::Internal::Multipart.certificate({ file: P12, password: "x", filename: "\xff" }) }
  end

  def test_refuses_a_with_response_call_that_sent_no_request
    view = Flashpi::Resources::Status::WithResponse.new(Object.new.tap do |fake|
      fake.define_singleton_method(:get) do |**|
        nil
      end
    end)
    error = assert_raises(Flashpi::Error) { view.get }
    assert_equal "The call sent no request, so there is no response to return", error.message
  end

  def test_with_response_keeps_the_same_view_and_shows_its_class
    client = Flashpi::Client.new(api_key: TEST_KEY)
    assert_same client.documents.with_response, client.documents.with_response
    assert_equal "#<Flashpi::Resources::Documents::WithResponse>", client.documents.with_response.inspect
    assert_equal "#<Flashpi::Resources::Invoices>", client.invoices.inspect
  end

  # The status carries the availability of the SRI's web services per environment, which Flashpi
  # checks every minute.
  def test_reads_the_availability_of_the_sri_from_the_status
    sri = { test: { status: "degraded", since: "2026-12-01T09:58:00.000Z", checkedAt: "2026-12-01T10:00:04.000Z",
                    latencyMs: 3200 },
            production: { status: "outage", since: "2026-12-01T09:59:00.000Z", checkedAt: "2026-12-01T10:00:10.000Z",
                          latencyMs: nil } }
    api = fake_api(json_response({ status: "operational", sri: }))
    status = api.client.status.get
    assert_equal "degraded", status.dig(:sri, :test, :status)
    assert_equal 3200, status.dig(:sri, :test, :latencyMs)
    assert_equal "outage", status.dig(:sri, :production, :status)
    assert_nil status.dig(:sri, :production, :latencyMs)
    assert typed?(status, "::Flashpi::Types::status")
    refute typed?({ status: "operational" }, "::Flashpi::Types::status")
    unknown = { status: "unknown", since: nil, checkedAt: nil, latencyMs: nil }
    assert typed?(unknown, "::Flashpi::Types::sri_environment_status")
    refute typed?(unknown.merge(status: "down"), "::Flashpi::Types::sri_environment_status")
    assert typed?(%w[operational degraded outage unknown], "::Array[::Flashpi::Types::sri_environment_status_status]")
  end

  def test_with_response_is_fiber_local
    api = fake_api(json_response({ a: 1 }), json_response({ b: 2 }))
    result = api.client.status.with_response.get
    assert_equal({ a: 1 }, result.data)
    assert_equal({ b: 2 }, api.client.status.get)
    assert_nil Thread.current[Flashpi::Internal::ResponseView::SLOT]
  end

  private

  # An accepted certificate as the API returns it.
  def certificate_body(warnings)
    { id: OTHER_ID, issuerId: ID, environment: "test", allModes: false, status: "accepted", usable: true,
      subject: "CN=PRUEBA", issuedBy: "CN=AC PRUEBA", serialNumber: "01", validFrom: "2026-01-01T00:00:00.000Z",
      validUntil: "2028-01-01T00:00:00.000Z", sha256Fingerprint: "ab" * 32, ruc: "1790012345001", revocation: nil,
      rejection: nil, warnings:, deletedAt: nil, createdAt: "2026-11-24T10:00:00.000Z",
      updatedAt: "2026-11-24T10:00:00.000Z" }
  end

  # An open certificate upload link as the API returns it from its creation.
  def upload_link_body
    { id: OTHER_ID, issuerId: ID, environment: "live", status: "active",
      url: "https://flashpi.com.ec/app/certificate-upload#token=t0k3n", attemptsLeft: 10, certificateId: nil,
      authorization: nil, expiresAt: "2027-01-06T15:00:00.000Z", usedAt: nil, revokedAt: nil,
      createdAt: "2026-12-30T15:00:00.000Z" }
  end

  # A `queued` export as the API returns it from its creation.
  def export_body
    { id: OTHER_ID, issuerId: ID, environment: "live", status: "queued", issueDateFrom: "2026-11-01",
      issueDateTo: "2026-11-30", documentCount: nil, processedCount: 0, xmlCount: nil, pdfCount: nil, sizeBytes: nil,
      failureCode: nil, createdAt: "2026-12-02T15:04:11.218Z", startedAt: nil, completedAt: nil, expiresAt: nil }
  end

  # A `ready` onboarding of a certificate with that holder, as the API returns it.
  def onboarding_body(holder)
    certificate = { serialNumber: "4f2a9c01", validFrom: "2026-01-01T00:00:00.000Z",
                    validTo: "2028-01-01T00:00:00.000Z", holder:,
                    issuingCa: { code: "SECURITY_DATA", displayName: "Security Data" },
                    identification: { ruc: "1790012345001", rucSource: "certificate", cedula: nil } }
    { id: ID, status: "ready", expiresAt: "2026-12-02T10:00:00.000Z", rejection: nil, certificate:,
      proposedRuc: "1790012345001", rucNeedsConfirmation: false, existingIssuer: nil, sri: nil, prefill: nil,
      completed: nil, createdAt: "2026-12-01T10:00:00.000Z", updatedAt: "2026-12-01T10:00:05.000Z" }
  end
end
