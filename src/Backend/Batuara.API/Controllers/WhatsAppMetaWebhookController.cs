using Batuara.Domain.Enums;
using Batuara.Infrastructure.Data;
using Batuara.Infrastructure.Notifications;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Batuara.API.Controllers
{
    [ApiController]
    [Route("api/webhooks/whatsapp-meta")]
    public class WhatsAppMetaWebhookController : ControllerBase
    {
        internal const string InboundSubject = "Mensagem recebida pelo WhatsApp";

        private readonly BatuaraDbContext _db;
        private readonly WhatsAppCloudApiOptions _options;
        private readonly ILogger<WhatsAppMetaWebhookController> _logger;

        public WhatsAppMetaWebhookController(
            BatuaraDbContext db,
            IOptions<WhatsAppCloudApiOptions> options,
            ILogger<WhatsAppMetaWebhookController> logger)
        {
            _db = db;
            _options = options.Value;
            _logger = logger;
        }

        [HttpGet]
        [AllowAnonymous]
        public IActionResult Verify(
            [FromQuery(Name = "hub.mode")] string? mode,
            [FromQuery(Name = "hub.verify_token")] string? verifyToken,
            [FromQuery(Name = "hub.challenge")] string? challenge)
        {
            if (mode == "subscribe"
                && !string.IsNullOrWhiteSpace(_options.WebhookVerifyToken)
                && verifyToken == _options.WebhookVerifyToken
                && !string.IsNullOrEmpty(challenge))
            {
                return Content(challenge, "text/plain");
            }

            _logger.LogWarning("WhatsApp Meta webhook verification rejected");
            return Forbid();
        }

        [HttpPost]
        [AllowAnonymous]
        public async Task<IActionResult> ReceiveWebhook()
        {
            string rawBody;
            using (var reader = new StreamReader(Request.Body, Encoding.UTF8))
            {
                rawBody = await reader.ReadToEndAsync();
            }

            if (!string.IsNullOrWhiteSpace(_options.AppSecret) && !IsValidSignature(rawBody))
            {
                _logger.LogWarning("WhatsApp Meta webhook rejected: invalid X-Hub-Signature-256");
                return Unauthorized();
            }

            var payload = JsonSerializer.Deserialize<MetaWebhookPayload>(rawBody);
            if (payload?.Entry == null)
            {
                return Ok(new { success = true });
            }

            foreach (var entry in payload.Entry)
            {
                if (entry.Changes == null)
                {
                    continue;
                }

                foreach (var change in entry.Changes)
                {
                    if (change.Value?.Statuses != null)
                    {
                        foreach (var status in change.Value.Statuses)
                        {
                            await ProcessStatusAsync(status);
                        }
                    }

                    var messages = change.Value?.Messages;
                    if (messages == null)
                    {
                        continue;
                    }

                    foreach (var message in messages)
                    {
                        var profileName = change.Value?.Contacts?
                            .FirstOrDefault(c => c.WaId == message.From)?.Profile?.Name;
                        await ProcessInboundMessageAsync(message, profileName);
                    }
                }
            }

            return Ok(new { success = true });
        }

        private bool IsValidSignature(string rawBody)
        {
            var header = Request.Headers["X-Hub-Signature-256"].FirstOrDefault();
            if (string.IsNullOrEmpty(header) || !header.StartsWith("sha256=", StringComparison.Ordinal))
            {
                return false;
            }

            using var hmac = new HMACSHA256(Encoding.UTF8.GetBytes(_options.AppSecret));
            var expected = "sha256=" + Convert.ToHexString(hmac.ComputeHash(Encoding.UTF8.GetBytes(rawBody))).ToLowerInvariant();
            return CryptographicOperations.FixedTimeEquals(
                Encoding.UTF8.GetBytes(expected), Encoding.UTF8.GetBytes(header));
        }

        private static readonly Dictionary<string, int> StatusRank = new()
        {
            ["Sent"] = 1, ["Delivered"] = 2, ["Read"] = 3
        };

        internal async Task ProcessStatusAsync(MetaWebhookStatus status)
        {
            if (string.IsNullOrWhiteSpace(status.Id) || string.IsNullOrWhiteSpace(status.Status))
            {
                return;
            }

            var mapped = status.Status.ToLowerInvariant() switch
            {
                "sent" => "Sent",
                "delivered" => "Delivered",
                "read" => "Read",
                "failed" => "Failed",
                _ => null
            };
            if (mapped == null)
            {
                return;
            }

            var error = status.Errors?.FirstOrDefault();
            var errorCode = error?.Code?.ToString();
            string? errorText = null;
            if (mapped == "Failed")
            {
                errorText = string.Join(" - ", new[] { errorCode, error?.Title }.Where(x => !string.IsNullOrWhiteSpace(x)));
                if (errorText.Length == 0)
                {
                    errorText = "Falha na entrega";
                }
            }

            // Resposta do Admin a uma mensagem de contato: registra a entrega e, se falhou, reabre a mensagem.
            var contact = await _db.ContactMessages
                .Include(x => x.WhatsAppMessages)
                .FirstOrDefaultAsync(x => x.WhatsAppMessages.Any(m => m.MessageId == status.Id && m.IsFromMe));
            if (contact != null)
            {
                if (contact.ApplyDeliveryStatus(status.Id, mapped, errorText))
                {
                    await _db.SaveChangesAsync();
                    _logger.LogInformation("Contact reply delivery status {Status} code {ErrorCode} for contact {Id}", mapped, errorCode ?? "-", contact.Id);
                }

                return;
            }

            var tab = await _db.BingoTabs.FirstOrDefaultAsync(x => x.CodeMessageId == status.Id || x.ReminderMessageId == status.Id);
            if (tab == null)
            {
                return;
            }

            _logger.LogInformation("Bingo message status {Status} code {ErrorCode}", mapped, errorCode ?? "-");

            if (tab.CodeMessageId == status.Id && ShouldApply(tab.CodeDeliveryStatus, mapped))
            {
                tab.UpdateCodeDelivery(mapped, errorText);
            }

            if (tab.ReminderMessageId == status.Id && ShouldApply(tab.ReminderDeliveryStatus, mapped))
            {
                tab.UpdateReminderDelivery(mapped, errorText);
            }

            await _db.SaveChangesAsync();
        }

        // Webhooks podem chegar fora de ordem: nao rebaixa Read/Delivered para estados anteriores.
        private static bool ShouldApply(string? current, string incoming)
        {
            if (incoming == "Failed" || current == null || !StatusRank.TryGetValue(current, out var currentRank))
            {
                return true;
            }

            return !StatusRank.TryGetValue(incoming, out var incomingRank) || incomingRank >= currentRank;
        }

        internal async Task ProcessInboundMessageAsync(MetaWebhookMessage message, string? profileName = null)
        {
            if (string.IsNullOrWhiteSpace(message.From) || string.IsNullOrWhiteSpace(message.Text?.Body))
            {
                _logger.LogInformation("Ignored non-text or empty inbound Meta message of type {Type}", message.Type);
                return;
            }

            var phone = message.From;
            var body = message.Text.Body;
            var messageId = string.IsNullOrWhiteSpace(message.Id) ? Guid.NewGuid().ToString() : message.Id;

            var threshold = DateTime.UtcNow.AddDays(-30);
            var candidates = await _db.ContactMessages
                .Include(x => x.WhatsAppMessages)
                .Where(x => x.WantsWhatsAppResponse && x.ReceivedAt >= threshold)
                .ToListAsync();

            var normalizedInputPhone = Application.Common.PhoneNumbers.PhoneNumberNormalizer.NormalizeBrazilMobile(phone);

            var contactMessage = candidates
                .Where(x => Application.Common.PhoneNumbers.PhoneNumberNormalizer.NormalizeBrazilMobile(x.Phone ?? string.Empty) == normalizedInputPhone)
                .OrderByDescending(x => x.ReceivedAt)
                .FirstOrDefault();

            if (contactMessage != null)
            {
                contactMessage.AddWhatsAppMessage(messageId, phone, "sistema", body, false, DateTime.UtcNow);
                contactMessage.MarkAsUnread();

                if (contactMessage.Status == ContactMessageStatus.Resolved)
                {
                    contactMessage.UpdateStatus(ContactMessageStatus.InProgress, "Reaberto automaticamente devido a resposta do visitante no WhatsApp.");
                }

                await _db.SaveChangesAsync();
                _logger.LogInformation("Mensagem recebida via WhatsApp (Meta) cadastrada no histórico da mensagem {Id}", contactMessage.Id);
            }
            else
            {
                // PM-040: o visitante iniciou a conversa pelo WhatsApp sem formulário recente; abre uma
                // thread para que apareça no Admin, entre no digest e possa ser respondida (janela de 24h aberta).
                var name = string.IsNullOrWhiteSpace(profileName) ? "Visitante WhatsApp" : profileName.Trim();
                var created = new Batuara.Domain.Entities.ContactMessage(
                    name, null, InboundSubject, body, phone, wantsWhatsAppResponse: true);
                created.AddWhatsAppMessage(messageId, phone, "sistema", body, false, DateTime.UtcNow);

                _db.ContactMessages.Add(created);
                await _db.SaveChangesAsync();
                _logger.LogInformation("Mensagem recebida via WhatsApp (Meta) sem contato prévio: nova mensagem de contato {Id} criada", created.Id);
            }
        }
    }

    public class MetaWebhookPayload
    {
        [JsonPropertyName("object")]
        public string? Object { get; set; }

        [JsonPropertyName("entry")]
        public List<MetaWebhookEntry>? Entry { get; set; }
    }

    public class MetaWebhookEntry
    {
        [JsonPropertyName("id")]
        public string? Id { get; set; }

        [JsonPropertyName("changes")]
        public List<MetaWebhookChange>? Changes { get; set; }
    }

    public class MetaWebhookChange
    {
        [JsonPropertyName("field")]
        public string? Field { get; set; }

        [JsonPropertyName("value")]
        public MetaWebhookValue? Value { get; set; }
    }

    public class MetaWebhookValue
    {
        [JsonPropertyName("contacts")]
        public List<MetaWebhookContact>? Contacts { get; set; }

        [JsonPropertyName("messages")]
        public List<MetaWebhookMessage>? Messages { get; set; }

        [JsonPropertyName("statuses")]
        public List<MetaWebhookStatus>? Statuses { get; set; }
    }

    public class MetaWebhookStatus
    {
        [JsonPropertyName("id")]
        public string? Id { get; set; }

        [JsonPropertyName("status")]
        public string? Status { get; set; }

        [JsonPropertyName("errors")]
        public List<MetaWebhookError>? Errors { get; set; }
    }

    public class MetaWebhookError
    {
        [JsonPropertyName("code")]
        public int? Code { get; set; }

        [JsonPropertyName("title")]
        public string? Title { get; set; }
    }

    public class MetaWebhookContact
    {
        [JsonPropertyName("wa_id")]
        public string? WaId { get; set; }

        [JsonPropertyName("profile")]
        public MetaWebhookProfile? Profile { get; set; }
    }

    public class MetaWebhookProfile
    {
        [JsonPropertyName("name")]
        public string? Name { get; set; }
    }

    public class MetaWebhookMessage
    {
        [JsonPropertyName("from")]
        public string? From { get; set; }

        [JsonPropertyName("id")]
        public string? Id { get; set; }

        [JsonPropertyName("timestamp")]
        public string? Timestamp { get; set; }

        [JsonPropertyName("type")]
        public string? Type { get; set; }

        [JsonPropertyName("text")]
        public MetaWebhookText? Text { get; set; }
    }

    public class MetaWebhookText
    {
        [JsonPropertyName("body")]
        public string? Body { get; set; }
    }
}
