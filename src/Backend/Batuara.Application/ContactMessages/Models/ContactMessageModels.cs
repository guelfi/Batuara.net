using Batuara.Domain.Enums;

namespace Batuara.Application.ContactMessages.Models
{
    public class ContactMessageDto
    {
        public int Id { get; set; }
        public string Name { get; set; } = string.Empty;
        public string Email { get; set; } = string.Empty;
        public string? Phone { get; set; }
        public string Subject { get; set; } = string.Empty;
        public string Message { get; set; } = string.Empty;
        public ContactMessageStatus Status { get; set; }
        public bool IsRead { get; set; }
        public bool WantsWhatsAppResponse { get; set; }
        public DateTime? WhatsAppResponseSentAt { get; set; }
        public string? WhatsAppResponseText { get; set; }
        public string? AdminNotes { get; set; }
        public DateTime ReceivedAt { get; set; }
        public DateTime CreatedAt { get; set; }
        public DateTime UpdatedAt { get; set; }
        public List<WhatsAppMessageDto> WhatsAppMessages { get; set; } = new();
    }

    public class CreateContactMessageRequest
    {
        public string Name { get; set; } = string.Empty;
        public string Email { get; set; } = string.Empty;
        public string? Phone { get; set; }
        public bool WantsWhatsAppResponse { get; set; }
        public string Subject { get; set; } = string.Empty;
        public string Message { get; set; } = string.Empty;
    }

    public class UpdateContactMessageStatusRequest
    {
        public ContactMessageStatus Status { get; set; }
        public string? AdminNotes { get; set; }
    }

    public class MarkContactMessageReadRequest
    {
        public bool IsRead { get; set; } = true;
    }

    public class SendContactWhatsAppResponseRequest
    {
        public string ResponseText { get; set; } = string.Empty;
    }

    public class WhatsAppMessageDto
    {
        public int Id { get; set; }
        public string MessageId { get; set; } = string.Empty;
        public string SenderPhone { get; set; } = string.Empty;
        public string RecipientPhone { get; set; } = string.Empty;
        public string Body { get; set; } = string.Empty;
        public bool IsFromMe { get; set; }
        public DateTime SentAt { get; set; }
        public string? DeliveryStatus { get; set; }
        public string? DeliveryError { get; set; }
        public DateTime? DeliveryUpdatedAt { get; set; }
    }
}
