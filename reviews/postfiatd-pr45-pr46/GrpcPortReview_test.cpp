// Review-only suite for postfiatd PR #46 (gRPC [port_grpc] port strict parse).
// Not proposed upstream. Copied into src/test/rpc/ of the base and merge trees by
// the review harness, so the same table runs against std::stoi (base) and
// beast::lexicalCastThrow<std::uint16_t> (head).
//
// Each case loads a config file string (the real file path: Section::append trims
// whitespace and drops "port =" with an empty value), builds a jtx::Env, and records
//   REJECT    jtx::Env threw std::runtime_error ("Error setting grpc server address")
//   <s>       Env started; the [port_grpc] port string read back afterwards.
//             fixConfigPorts() replaces it with the bound port only when
//             lexicalCast<std::uint16_t> of the configured string is 0 (parse
//             failure or "0"); otherwise the configured string stays as written
//             (e.g. "+50051", "050051"), which is what server_info reports
//   EPHEMERAL Env started on an OS-chosen port (requested port 0)
//   NOGRPC    Env started and the port key was absent (gRPC disabled)
// The expected column is chosen by the PR46_REVIEW_LABEL env var (base|head).
// One "ROW" log line per case so the run log doubles as the result table.

#include <test/jtx.h>

#include <xrpld/core/ConfigSections.h>

#include <xrpl/beast/unit_test.h>

#include <cstdlib>
#include <stdexcept>
#include <string>

namespace ripple {
namespace test {

class GrpcPortReview_test : public beast::unit_test::suite
{
    static std::unique_ptr<Config>
    makeConfig(std::string const& portLine)
    {
        auto p = std::make_unique<Config>();
        p->loadFromString(
            "[port_grpc]\n"
            "ip = 127.0.0.1\n" +
            portLine + "\n");
        setupConfigForUnitTests(*p);
        return p;
    }

    std::string
    observe(std::string const& portLine)
    {
        try
        {
            jtx::Env env(*this, makeConfig(portLine));
            auto const& sec = env.app().config()[SECTION_PORT_GRPC];
            auto const port = sec.get("port");
            if (!port)
                return "NOGRPC";
            return *port;
        }
        catch (std::runtime_error const&)
        {
            return "REJECT";
        }
    }

public:
    void
    run() override
    {
        char const* envLabel = std::getenv("PR46_REVIEW_LABEL");
        std::string const label = envLabel ? envLabel : "";
        if (!BEAST_EXPECT(label == "base" || label == "head"))
            return;
        bool const head = label == "head";

        // config line | expected on base (std::stoi -> unsigned short) |
        // expected on head (lexicalCastThrow<std::uint16_t>)
        struct Case
        {
            char const* line;
            char const* base;
            char const* head;
        };
        Case const cases[] = {
            // the PR's own three cases
            {"port = 50051junk", "50051", "REJECT"},
            {"port = -1", "65535", "REJECT"},
            {"port = 65536", "EPHEMERAL", "REJECT"},
            // valid / boundary
            {"port = 50051", "50051", "50051"},
            {"port = 65535", "65535", "65535"},
            {"port = 0", "EPHEMERAL", "EPHEMERAL"},
            {"port = 050051", "050051", "050051"},
            // leading '+' (lexicalCast strips one '+')
            {"port = +50051", "+50051", "+50051"},
            {"port = ++50051", "REJECT", "REJECT"},
            // other non-decimal shapes
            {"port = 0x1f", "EPHEMERAL", "REJECT"},
            {"port = 1e4", "1", "REJECT"},
            {"port = -0", "EPHEMERAL", "REJECT"},
            {"port = abc", "REJECT", "REJECT"},
            {"port = 99999999999", "REJECT", "REJECT"},
            {"port = 131073", "1", "REJECT"},
            // whitespace / comments are handled by the config reader first
            {"port =    50051   ", "50051", "50051"},
            {"port = 50051 # comment", "50051", "50051"},
            {"port = 50 051", "50", "REJECT"},
            // empty value: the key is dropped by the reader, gRPC silently off
            {"port =", "NOGRPC", "NOGRPC"},
        };

        testcase("gRPC port parse table (" + label + ")");
        int mismatches = 0;
        for (auto const& c : cases)
        {
            std::string const expected = head ? c.head : c.base;
            std::string observed = observe(c.line);
            if (expected == "EPHEMERAL" && observed != "REJECT" &&
                observed != "NOGRPC" && observed != "0" &&
                observed.find_first_not_of("0123456789") ==
                    std::string::npos)
                observed = "EPHEMERAL(" + observed + ")";
            bool const ok = observed == expected ||
                (expected == "EPHEMERAL" &&
                 observed.rfind("EPHEMERAL(", 0) == 0);
            if (!ok)
                ++mismatches;
            log << "ROW\t" << label << "\t[" << c.line << "]\texpected="
                << expected << "\tobserved=" << observed << "\t"
                << (ok ? "OK" : "MISMATCH") << std::endl;
            BEAST_EXPECTS(ok, std::string(c.line) + " -> " + observed);
        }
        log << "SUMMARY\t" << label << "\tcases=" << std::size(cases)
            << "\tmismatches=" << mismatches << std::endl;
    }
};

BEAST_DEFINE_TESTSUITE_MANUAL(GrpcPortReview, rpc, ripple);

}  // namespace test
}  // namespace ripple
