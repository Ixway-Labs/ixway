# AI bill of materials

The **Bill of materials** lists what your organization's AI traffic used,
from models and backends to tools, skills and network destinations, and how
it knows each fact. Export it for an auditor or a customer.

**Who can do this:** an organization-wide reader (Owner, Platform operator,
Finance, Leader or Security admin, unless unit-scoped). Exporting also needs
**Export usage and spend reports**. Only an Owner or Security admin can make
declarations.

**What you need first:** traffic through ixway in the window. See
[why is this page empty?](why-is-this-page-empty.md)

## Read the bill {: #read}

Open **Organization › Observe › Agents**, then **Bill of materials**
(`/agents/bill-of-materials`). Key, model and backend filters are in
**Advanced filters**.

The tiles are **Components**, **Models**, **Supplier services**, **Tools
called** and **Cannot assert**. A model is named as **dispatched**, the model
ixway sent the request to. Its version is the model id the provider reported,
when it reported exactly one.

**Components** lists every component; a picker in its header narrows it to
one kind. **Basis** says how the bill knows each component:

| Basis | Meaning |
|---|---|
| **Observed** | Read from traffic |
| **Configured** | A gateway setting ixway acts on, as it is now, not as it was when the request ran |
| **Catalogue** | The bundled model catalogue |
| **Inferred** | A stated rule, such as a tool's source from its name |
| **Declared** | Your statement about a third party, which ixway neither uses nor checks |

**Limits of the bill** lists each blank field and why. A dash is
unknown, never zero. **About this bill** shows your declarations.

System-prompt fingerprints are listed only for readers with **Read captured
request content** on every project; others see a count. No person appears on
the page or in an export.

<figure class="ix-shot"><img class="ix-shot-light" src="images/aibom-tiles-components-export-light.webp" alt="Bill of materials for the last 7 days: the Components, Models, Supplier services and Tools called tiles, About this bill and Limits of the bill below them, and the Export menu open beside the heading showing the file choices, the host and sharing-marking options, and Download." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/aibom-tiles-components-export-dark.webp" alt="Bill of materials for the last 7 days: the Components, Models, Supplier services and Tools called tiles, About this bill and Limits of the bill below them, and the Export menu open beside the heading showing the file choices, the host and sharing-marking options, and Download." width="1440" loading="lazy"></figure>

## Declare what traffic cannot show {: #declare}

Traffic cannot show who answers for the bill, the system it describes, or a
supplier's terms. You state them in Settings.

1. Open **Settings › Data & Privacy**, then the **Bill of materials** panel.
   **Edit declarations** on the bill opens it.
2. Under **Author and subject**, enter the **Organization** and the **Subject
   system**, and optionally **Intended use** and **Default sharing marking**.
   Choose **Stage**.
3. Under **Supplier declarations**, open a backend and fill in what you know,
   such as **Hosting region**, **Data retention** or **Training use**.
4. Optional: give a field **Evidence (https URL or document id)** and an
   **Evidence date**.
5. Choose **Stage**, then **Review** and **Save** in the review bar.
6. **Check:** **About this bill** shows your organization as **Declared**, and
   the fields you filled leave **Limits of the bill**.

Name an organization, never a person: an email address is refused. A
declaration that contradicts the configuration shows as **Declaration
disagrees with configuration**. See
[bill of materials settings](bill-of-materials.md).

## Export the bill {: #export}

1. Choose **Export** beside the heading.
2. Under **File**, pick **CycloneDX 1.7 JSON**, **Components CSV**,
   **Unknowns CSV** or **Relationships CSV**.
3. Leave **Include private host names** off unless the reader may see your
   internal hosts.
4. Choose a **Sharing marking**, from **TLP:CLEAR** to **TLP:RED**. It
   defaults to your declared marking, else **TLP:AMBER**.
5. Choose **Download**.
6. **Check:** the file saves and the page stays as it was. A refused download
   is reported on the page.

Every file is the whole filtered bill, whatever kind the table shows. It
carries its marking, and the security audit records it. With private host
names off, private hosts become a placeholder that keeps their scope.
Fingerprints leave only with **Export captured request content**.

## Read definition-hash drift {: #drift}

A tool or a skill carries no version on the wire, so the bill names each
definition it saw by hash. Under **Version**, a highlighted count above one,
such as **2 definitions** or **2 bodies**, means the schema or instructions
changed during the window. To see what changed, export two bills over different
windows and compare the hashes. See
[definition hashes](bill-of-materials.md#definition-hashes).

## If it's empty {: #empty}

No request matched the window and filter: widen the window or clear the
filter. The newest traffic has no harness until it is derived into a
session.

## Related {: #related}

- [Bill of materials settings](bill-of-materials.md)
- [MCP servers your agents use](observed-mcp-servers.md)
- [Network destinations](network-destinations.md)
- [Access: roles and disclosure](access.md#accounts-and-roles)
- [Metrics: bill of materials](metrics.md)
