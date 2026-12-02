defmodule MedicaidClaimsChecker.Leie.ImporterTest do
  use MedicaidClaimsChecker.DataCase, async: true

  import ExUnit.CaptureLog

  alias MedicaidClaimsChecker.Leie.{Exclusion, Importer}
  alias MedicaidClaimsChecker.Repo

  # OIG's header, with its line endings (CRLF), as in UPDATED.csv.
  @header "LASTNAME,FIRSTNAME,MIDNAME,BUSNAME,GENERAL,SPECIALTY,UPIN,NPI,DOB,ADDRESS,CITY,STATE,ZIP,EXCLTYPE,EXCLDATE,REINDATE,WAIVERDATE,WVRSTATE"

  # Rows shaped like real ones (names and NPIs made up).
  @person "SMITH,JANE,A,,IND- LIC HC SERV PRO,NURSE/NURSES AIDE,,1234567893,19700215,12 MAIN ST,AUSTIN,TX,78701,1128b4,20190320,0,0,"
  @business_a ",,,\"ACME DME, INC\",OTHER BUSINESS,DME - GENERAL,,0,,1601 BROAD ST,MIAMI,FL,33101,1128a1,20200319,0,0,"
  @business_b ",,,\"ACME DME, INC\",OTHER BUSINESS,DME - GENERAL,,0,,300 HIGHLAND BLVD,MIAMI,FL,33102,1128a1,20200319,0,0,"
  @no_date "DOE,JOHN,,,PHARMACY,,,0,,1 ELM ST,RENO,NV,89501,1128a1,0,0,0,"

  defp csv(rows), do: Enum.join([@header | rows], "\r\n") <> "\r\n"

  defp run_import(rows, opts \\ []) do
    capture_log(fn ->
      send(self(), Importer.import_csv(csv(rows), Keyword.merge([min_rows: 0], opts)))
    end)

    assert_received result
    result
  end

  test "imports each field, with OIG's 0 read as no NPI or date" do
    assert {:ok, 2} = run_import([@person, @business_a])

    person = Repo.get_by!(Exclusion, last_name: "SMITH")
    assert person.first_name == "JANE"
    assert person.middle_name == "A"
    assert person.business_name == nil
    assert person.npi == "1234567893"
    assert person.dob == ~D[1970-02-15]
    assert person.exclusion_type == "1128b4"
    assert person.exclusion_date == ~D[2019-03-20]
    assert person.reinstatement_date == nil
    assert person.waiver_state == nil
    assert person.removed_on == nil

    business = Repo.get_by!(Exclusion, business_name: "ACME DME, INC")
    assert business.npi == nil
    assert business.dob == nil
    assert business.specialty == "DME - GENERAL"
  end

  test "keeps one business listed at two addresses as two rows, and drops exact duplicates" do
    assert {:ok, 2} = run_import([@business_a, @business_b, @business_a])
    assert Repo.aggregate(Exclusion, :count) == 2
  end

  test "skips a row with no exclusion date" do
    assert {:ok, 1} = run_import([@person, @no_date])
  end

  test "a row missing from a later file is kept with removed_on, and cleared if it returns" do
    {:ok, 2} = run_import([@person, @business_a], now: ~U[2026-01-05 12:00:00Z])
    {:ok, 1} = run_import([@business_a], now: ~U[2026-02-05 12:00:00Z])

    assert Repo.get_by!(Exclusion, last_name: "SMITH").removed_on == ~D[2026-02-05]
    assert Repo.get_by!(Exclusion, business_name: "ACME DME, INC").removed_on == nil

    {:ok, 2} = run_import([@person, @business_a], now: ~U[2026-03-05 12:00:00Z])
    assert Repo.get_by!(Exclusion, last_name: "SMITH").removed_on == nil
  end

  test "later imports keep the date a row was first found missing" do
    {:ok, _} = run_import([@person, @business_a], now: ~U[2026-01-05 12:00:00Z])
    {:ok, _} = run_import([@business_a], now: ~U[2026-02-05 12:00:00Z])
    {:ok, _} = run_import([@business_a], now: ~U[2026-03-05 12:00:00Z])

    assert Repo.get_by!(Exclusion, last_name: "SMITH").removed_on == ~D[2026-02-05]
  end

  test "a file far smaller than expected is refused and the list is kept" do
    {:ok, 2} = run_import([@person, @business_a])

    assert {:error, message} = run_import([@business_a], min_rows: 2)
    assert message =~ "only 1 usable rows"
    assert Repo.aggregate(from(e in Exclusion, where: is_nil(e.removed_on)), :count) == 2
  end

  test "names any missing columns" do
    bad = String.replace(@header, ",EXCLDATE", "") <> "\r\n"
    assert {:error, "LEIE file is missing columns: EXCLDATE"} = Importer.import_csv(bad)
  end

  test "an empty file is an error" do
    assert {:error, "LEIE file is empty"} = Importer.import_csv("")
  end

  test "an HTML page instead of the CSV is refused" do
    assert {:error, message} = Importer.import_csv("<html><body>Not found</body></html>")
    assert message =~ "missing columns"
  end

  describe "download_and_import/2" do
    test "downloads and imports the file" do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/UPDATED.csv", fn conn ->
        conn |> Plug.Conn.put_resp_content_type("text/csv") |> Plug.Conn.resp(200, csv([@person]))
      end)

      capture_log(fn ->
        assert {:ok, 1} =
                 Importer.download_and_import("http://localhost:#{bypass.port}/UPDATED.csv",
                   min_rows: 0
                 )
      end)
    end

    test "reports an HTTP error" do
      bypass = Bypass.open()
      Bypass.expect_once(bypass, "GET", "/UPDATED.csv", &Plug.Conn.resp(&1, 404, "missing"))

      capture_log(fn ->
        assert {:error, "Download failed with HTTP 404"} =
                 Importer.download_and_import("http://localhost:#{bypass.port}/UPDATED.csv")
      end)
    end
  end

  test "parse_date reads YYYYMMDD and treats anything else as no date" do
    assert Importer.parse_date("20261119") == ~D[2026-11-19]
    assert Importer.parse_date("0") == nil
    assert Importer.parse_date("") == nil
    assert Importer.parse_date("20261340") == nil
  end
end
