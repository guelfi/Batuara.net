using System;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace Batuara.Infrastructure.Data.Migrations
{
    /// <inheritdoc />
    public partial class AddWhatsAppMessageDeliveryStatus : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<string>(
                name: "DeliveryError",
                schema: "batuara",
                table: "WhatsAppMessages",
                type: "character varying(200)",
                maxLength: 200,
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "DeliveryStatus",
                schema: "batuara",
                table: "WhatsAppMessages",
                type: "character varying(20)",
                maxLength: 20,
                nullable: true);

            migrationBuilder.AddColumn<DateTime>(
                name: "DeliveryUpdatedAt",
                schema: "batuara",
                table: "WhatsAppMessages",
                type: "timestamp with time zone",
                nullable: true);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "DeliveryError",
                schema: "batuara",
                table: "WhatsAppMessages");

            migrationBuilder.DropColumn(
                name: "DeliveryStatus",
                schema: "batuara",
                table: "WhatsAppMessages");

            migrationBuilder.DropColumn(
                name: "DeliveryUpdatedAt",
                schema: "batuara",
                table: "WhatsAppMessages");
        }
    }
}
