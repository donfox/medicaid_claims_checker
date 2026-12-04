defmodule MedicaidClaimsChecker.Claims.ClaimView do
  @moduledoc """
  Turns a stored claim (`edi_files.json_output`, the translated 837 form)
  into the sections the claim page shows.

  Member details that identify a person (names, member ID, date of birth,
  address, group number) are kept apart in `member/1`, which the page shows
  only after an audited reveal (HIPAA minimum necessary; docs/CLAIM_REVIEW.md,
  "BA claim review"). Everything else, including the member's sex and age
  in years (90+ above 89, a HIPAA Safe Harbor identifier otherwise), is in
  `summary/1`.

  Claims arrive from many senders, so every field may be missing or of an
  unexpected type: missing values come back as nil, never as a crash.
  """

  @doc "The claim's details that identify no member."
  def summary(claim) do
    first_service = first_service_date(claim)

    %{
      claim_id: text(dig(claim, ["claim_id"])),
      transaction_type: text(dig(claim, ["transaction_type"])),
      frequency_code: text(dig(claim, ["claim_details", "frequency_code"])),
      place_of_service: text(dig(claim, ["claim_details", "place_of_service"])),
      statement_from: date(dig(claim, ["claim_details", "statement_from_date"])),
      statement_to: date(dig(claim, ["claim_details", "statement_to_date"])),
      admission_date: date(dig(claim, ["claim_details", "admission_date"])),
      total_charges:
        money(dig(claim, ["claim_totals", "total_charges"]) || dig(claim, ["financial", "claim_amount"])),
      authorization_number: text(dig(claim, ["authorization", "authorization_number"])),
      payer: text(dig(claim, ["payer", "name"])),
      payer_id: text(dig(claim, ["payer", "payer_id"])),
      submitter: text(dig(claim, ["submitter", "name"])),
      billing_provider: provider(dig(claim, ["billing_provider"]) || dig(claim, ["provider"])),
      rendering_provider: provider(dig(claim, ["rendering_provider"])),
      member_sex: text(dig(claim, ["patient", "gender"]) || dig(claim, ["subscriber", "gender"])),
      member_age: age(birth_date(claim), first_service)
    }
  end

  @doc "The member details that identify a person; shown only after a reveal."
  def member(claim) do
    patient = dig(claim, ["patient", "name"])
    subscriber = dig(claim, ["subscriber"])

    %{
      patient_name:
        full_name([dig(patient, ["first"]), dig(patient, ["middle"]), dig(patient, ["last"])]),
      subscriber_name:
        full_name([
          dig(subscriber, ["first_name"]),
          dig(subscriber, ["middle_name"]),
          dig(subscriber, ["last_name"])
        ]),
      member_id: text(dig(subscriber, ["member_id"])),
      date_of_birth: date(birth_date(claim)),
      address: address(dig(subscriber, ["address"])),
      group_number: text(dig(subscriber, ["group_number"])),
      relationship_code: text(dig(subscriber, ["relationship_code"]))
    }
  end

  @doc "The diagnosis codes, in claim order, ICD-10 codes with their dot."
  def diagnosis_codes(claim) do
    claim
    |> dig(["diagnosis_codes"])
    |> list()
    |> Enum.filter(&is_map/1)
    |> Enum.with_index(1)
    |> Enum.map(fn {d, pointer} ->
      %{pointer: pointer, code: icd(text(d["code"])), kind: diagnosis_kind(d["qualifier"])}
    end)
  end

  @doc "The service lines, in claim order."
  def service_lines(claim) do
    claim
    |> dig(["service_lines"])
    |> list()
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn l ->
      %{
        line_number: text(l["line_number"]),
        date_from: date(l["date_of_service"]),
        date_to: date(l["date_of_service_end"]),
        procedure_code: text(l["procedure_code"]),
        modifiers: l["modifiers"] |> list() |> Enum.map(&text/1) |> Enum.reject(&is_nil/1),
        revenue_code: text(l["revenue_code"]),
        units: text(l["units"]),
        unit_type: text(l["unit_type"]),
        charge: money(l["charge_amount"]),
        place_of_service: text(l["place_of_service"]),
        diagnosis_pointer: text(l["diagnosis_pointer"])
      }
    end)
  end

  @doc "The stored claim as indented JSON (it holds member details)."
  def original(claim), do: Jason.encode!(claim, pretty: true)

  @doc """
  Age in whole years on `on` (a `Date`), from a CCYYMMDD or CCYY-MM-DD
  birth date; "90+"
  above 89; nil when either date is missing or unreadable.
  """
  def age(birth, %Date{} = on) do
    with %Date{} = born <- parse_date(birth),
         years when years >= 0 <- years_between(born, on) do
      if years > 89, do: "90+", else: Integer.to_string(years)
    else
      _ -> nil
    end
  end

  def age(_birth, _on), do: nil

  # --- helpers ---

  defp birth_date(claim),
    do: dig(claim, ["patient", "date_of_birth"]) || dig(claim, ["subscriber", "date_of_birth"])

  # The earliest service line date, else the statement start, else today.
  defp first_service_date(claim) do
    claim
    |> dig(["service_lines"])
    |> list()
    |> Enum.map(&(is_map(&1) && parse_date(&1["date_of_service"])))
    |> Enum.filter(&match?(%Date{}, &1))
    |> Enum.min(Date, fn ->
      parse_date(dig(claim, ["claim_details", "statement_from_date"])) || Date.utc_today()
    end)
  end

  defp years_between(born, on) do
    years = on.year - born.year
    if {on.month, on.day} < {born.month, born.day}, do: years - 1, else: years
  end

  defp provider(p) when is_map(p) do
    case %{
           name: text(p["name"]),
           npi: text(p["npi"]),
           taxonomy: text(p["taxonomy"]),
           address: address(p["address"])
         } do
      %{name: nil, npi: nil} -> nil
      view -> view
    end
  end

  defp provider(_), do: nil

  defp address(a) when is_map(a) do
    city_state = [text(a["city"]), text(a["state"])] |> Enum.reject(&is_nil/1) |> Enum.join(", ")

    [text(a["street"]), city_state, text(a["zip"])]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " ")
    end
  end

  defp address(_), do: nil

  defp full_name(parts) do
    case parts |> Enum.map(&text/1) |> Enum.reject(&is_nil/1) do
      [] -> nil
      names -> Enum.join(names, " ")
    end
  end

  defp diagnosis_kind(q) when q in ["ABK", "BK"], do: "Principal"
  defp diagnosis_kind(q) when q in ["ABJ", "BJ"], do: "Admitting"
  defp diagnosis_kind(q) when q in ["APR", "PR"], do: "Reason for visit"
  defp diagnosis_kind(_), do: "Other"

  # ICD-10-CM codes are stored without their dot: Z0000 is Z00.00.
  defp icd(code) when is_binary(code) and byte_size(code) > 3,
    do: String.slice(code, 0, 3) <> "." <> String.slice(code, 3..-1//1)

  defp icd(code), do: code

  defp date(value) do
    case parse_date(value) do
      %Date{} = d -> Date.to_iso8601(d)
      nil -> text(value)
    end
  end

  # CCYYMMDD, as X12 writes dates; CCYY-MM-DD, as some JSON claims do.
  defp parse_date(<<y::binary-4, "-", m::binary-2, "-", d::binary-2>>), do: parse_date(y <> m <> d)

  defp parse_date(<<y::binary-4, m::binary-2, d::binary-2>>) do
    with {year, ""} <- Integer.parse(y),
         {month, ""} <- Integer.parse(m),
         {day, ""} <- Integer.parse(d),
         {:ok, date} <- Date.new(year, month, day) do
      date
    else
      _ -> nil
    end
  end

  defp parse_date(_), do: nil

  # "$64,000.00"; a negative amount (an adjustment) as "-$12.50".
  defp money(n) when is_number(n) do
    [whole, cents] = n |> abs() |> Kernel./(1) |> :erlang.float_to_binary(decimals: 2) |> String.split(".")

    grouped =
      whole
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map_join(",", &Enum.join/1)
      |> String.reverse()

    if(n < 0, do: "-$", else: "$") <> grouped <> "." <> cents
  end

  defp money(s) when is_binary(s) do
    case Float.parse(s) do
      {n, ""} -> money(n)
      _ -> text(s)
    end
  end

  defp money(_), do: nil

  defp text(nil), do: nil
  defp text(""), do: nil
  defp text(s) when is_binary(s), do: s
  defp text(n) when is_number(n), do: to_string(n)
  defp text(_), do: nil

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  defp dig(value, []), do: value
  defp dig(map, [key | rest]) when is_map(map), do: dig(Map.get(map, key), rest)
  defp dig(_, _), do: nil
end
