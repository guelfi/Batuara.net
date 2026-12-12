using Batuara.Domain.Common;

namespace Batuara.Domain.Entities
{
    public class WhatsAppMessage : BaseEntity
    {
        public int ContactMessageId { get; private set; }
        public string MessageId { get; private set; } = string.Empty;
        public string SenderPhone { get; private set; } = string.Empty;
        public string RecipientPhone { get; private set; } = string.Empty;
        public string Body { get; private set; } = string.Empty;
        public bool IsFromMe { get; private set; }
        public DateTime SentAt { get; private set; }
        // Estado de entrega informado pela Meta via webhook: Sent, Delivered, Read ou Failed.
        public string? DeliveryStatus { get; private set; }
        public string? DeliveryError { get; private set; }
        public DateTime? DeliveryUpdatedAt { get; private set; }

        private WhatsAppMessage() { }

        public WhatsAppMessage(int contactMessageId, string messageId, string senderPhone, string recipientPhone, string body, bool isFromMe, DateTime sentAt, string? deliveryStatus = null)
        {
            ContactMessageId = contactMessageId;
            MessageId = string.IsNullOrWhiteSpace(messageId) ? throw new ArgumentException("MessageId cannot be empty", nameof(messageId)) : messageId.Trim();
            SenderPhone = string.IsNullOrWhiteSpace(senderPhone) ? throw new ArgumentException("SenderPhone cannot be empty", nameof(senderPhone)) : senderPhone.Trim();
            RecipientPhone = string.IsNullOrWhiteSpace(recipientPhone) ? throw new ArgumentException("RecipientPhone cannot be empty", nameof(recipientPhone)) : recipientPhone.Trim();
            Body = body ?? string.Empty;
            IsFromMe = isFromMe;
            SentAt = DateTime.SpecifyKind(sentAt, DateTimeKind.Utc);
            DeliveryStatus = deliveryStatus;
            DeliveryUpdatedAt = deliveryStatus == null ? null : DateTime.UtcNow;
        }

        private static readonly Dictionary<string, int> StatusRank = new()
        {
            ["Accepted"] = 0, ["Sent"] = 1, ["Delivered"] = 2, ["Read"] = 3
        };

        /// <summary>Aplica um status da Meta sem rebaixar (webhooks chegam fora de ordem). Failed sempre vale.</summary>
        public bool ApplyDelivery(string status, string? error)
        {
            if (status != "Failed" && DeliveryStatus != null
                && StatusRank.TryGetValue(DeliveryStatus, out var current)
                && StatusRank.TryGetValue(status, out var incoming)
                && incoming < current)
            {
                return false;
            }

            DeliveryStatus = status;
            DeliveryError = status == "Failed" ? (error?.Length > 200 ? error[..200] : error) : null;
            DeliveryUpdatedAt = DateTime.UtcNow;
            return true;
        }
    }
}
