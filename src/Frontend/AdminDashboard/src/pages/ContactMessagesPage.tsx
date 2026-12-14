import React, { useCallback, useEffect, useState } from 'react';
import {
  Alert,
  Badge,
  Box,
  Button,
  Chip,
  CircularProgress,
  Drawer,
  Dialog,
  DialogActions,
  DialogContent,
  DialogTitle,
  FormControl,
  IconButton,
  InputAdornment,
  InputLabel,
  MenuItem,
  Paper,
  Select,
  Snackbar,
  Stack,
  Tab,
  Tabs,
  TextField,
  ToggleButton,
  ToggleButtonGroup,
  Tooltip,
  Typography,
  useMediaQuery,
  useTheme,
} from '@mui/material';
import { DataGrid, GridActionsCellItem, GridColDef } from '@mui/x-data-grid';
import {
  Edit as EditIcon,
  Close as CloseIcon,
  FilterList as FilterListIcon,
  MarkEmailRead as MarkReadIcon,
  MarkEmailUnread as MarkUnreadIcon,
  WhatsApp as WhatsAppIcon,
} from '@mui/icons-material';
import apiService from '../services/api';
import { ContactMessage, ContactMessageStatus } from '../types';

const getStatusLabel = (status: ContactMessageStatus) => {
  switch (status) {
    case ContactMessageStatus.New:
      return 'Nova';
    case ContactMessageStatus.InProgress:
      return 'Em atendimento';
    case ContactMessageStatus.Resolved:
      return 'Resolvida';
    case ContactMessageStatus.Archived:
      return 'Arquivada';
    default:
      return 'Nova';
  }
};

const getStatusColor = (status: ContactMessageStatus): 'default' | 'warning' | 'info' | 'success' => {
  switch (status) {
    case ContactMessageStatus.New:
      return 'warning';
    case ContactMessageStatus.InProgress:
      return 'info';
    case ContactMessageStatus.Resolved:
      return 'success';
    default:
      return 'default';
  }
};

const MAX_WHATSAPP_RESPONSE_LENGTH = 1024;

const DELIVERY_LABELS: Record<string, { label: string; color: 'default' | 'info' | 'success' | 'error' }> = {
  Accepted: { label: 'Enviando…', color: 'default' },
  Sent: { label: 'Enviada', color: 'info' },
  Delivered: { label: 'Entregue', color: 'success' },
  Read: { label: 'Lida', color: 'success' },
  Failed: { label: 'Não entregue', color: 'error' },
};

// Texto livre só vale dentro de 24h da última mensagem do visitante pelo WhatsApp; fora disso a resposta sai por modelo aprovado.
const isWhatsAppWindowOpen = (message: ContactMessage) => {
  const lastInbound = (message.whatsAppMessages || [])
    .filter((m) => !m.isFromMe)
    .map((m) => new Date(m.sentAt).getTime())
    .reduce((max, t) => Math.max(max, t), 0);
  return lastInbound > 0 && Date.now() - lastInbound < 24 * 60 * 60 * 1000;
};

// Modelo que envolve a resposta, quando ela não puder seguir como texto livre.
const getReplyTemplate = (message: ContactMessage) =>
  isWhatsAppWindowOpen(message) ? undefined : message.replyTemplate;

const getMaxResponseLength = (message: ContactMessage) =>
  getReplyTemplate(message)?.maxLength ?? MAX_WHATSAPP_RESPONSE_LENGTH;

// Mesmo achatamento feito pela API: a Meta não aceita quebra de linha nem espaços seguidos no texto do modelo.
const flattenTemplateText = (text: string) => text.replace(/[\r\n\t]/g, ' ').replace(/ {2,}/g, ' ').trim();

const getWhatsAppSemaphore = (message: ContactMessage) => {
  const lastMsg = message.whatsAppMessages && message.whatsAppMessages.length > 0
    ? message.whatsAppMessages[message.whatsAppMessages.length - 1]
    : null;

  let color: string;
  let tooltip: string;

  if (lastMsg && !lastMsg.isFromMe) {
    color = 'warning.main';
    tooltip = 'Visitante respondeu — aguardando retorno da Casa';
  } else if (message.whatsAppResponseSentAt) {
    color = 'success.main';
    tooltip = 'Respondida pelo WhatsApp';
  } else if (message.wantsWhatsAppResponse) {
    color = 'warning.main';
    tooltip = 'Solicitou resposta pelo WhatsApp — aguardando envio';
  } else {
    color = 'action.disabled';
    tooltip = 'Não solicitou resposta pelo WhatsApp';
  }

  return (
    <Tooltip title={tooltip}>
      <WhatsAppIcon fontSize="small" sx={{ color, verticalAlign: 'middle' }} />
    </Tooltip>
  );
};

const getWhatsAppChip = (message: ContactMessage) => {
  const lastMsg = message.whatsAppMessages && message.whatsAppMessages.length > 0
    ? message.whatsAppMessages[message.whatsAppMessages.length - 1]
    : null;

  if (lastMsg && !lastMsg.isFromMe) {
    return <Chip size="small" color="error" icon={<WhatsAppIcon />} label="Respondeu" sx={{ fontWeight: 700 }} />;
  }

  if (message.whatsAppResponseSentAt) {
    return <Chip size="small" color="success" icon={<WhatsAppIcon />} label="Respondida" />;
  }

  if (message.wantsWhatsAppResponse) {
    return <Chip size="small" color="info" icon={<WhatsAppIcon />} label="Solicitou" />;
  }

  return <Chip size="small" variant="outlined" label="Não solicitou" />;
};

const ContactMessagesPage: React.FC = () => {
  const theme = useTheme();
  const isXs = useMediaQuery(theme.breakpoints.down('sm'));

  const [messages, setMessages] = useState<ContactMessage[]>([]);
  const [loading, setLoading] = useState(false);
  const [unreadCount, setUnreadCount] = useState(0);
  const [messagesError, setMessagesError] = useState<string | null>(null);
  const [messageFilter, setMessageFilter] = useState('');
  const [statusFilter, setStatusFilter] = useState<'all' | ContactMessageStatus>('all');
  const [readFilter, setReadFilter] = useState<'all' | 'unread' | 'read'>('all');
  const [mobileFiltersOpen, setMobileFiltersOpen] = useState(false);
  const [paginationModel, setPaginationModel] = useState({ page: 0, pageSize: 10 });
  const [totalCount, setTotalCount] = useState(0);
  const [selectedMessage, setSelectedMessage] = useState<ContactMessage | null>(null);
  const [dialogOpen, setDialogOpen] = useState(false);
  const [tabValue, setTabValue] = useState(0);
  const [whatsAppResponse, setWhatsAppResponse] = useState('');
  const [sendingWhatsApp, setSendingWhatsApp] = useState(false);
  const [feedback, setFeedback] = useState<{ open: boolean; message: string; severity: 'success' | 'error' }>({
    open: false,
    message: '',
    severity: 'success',
  });

  const loadUnreadCount = useCallback(async () => {
    try {
      const count = await apiService.getContactMessagesUnreadCount();
      setUnreadCount(count);
    } catch (_) {}
  }, []);

  const loadMessages = useCallback(async () => {
    setLoading(true);
    setMessagesError(null);
    try {
      const response = await apiService.getContactMessages({
        q: messageFilter || undefined,
        status: statusFilter === 'all' ? undefined : statusFilter,
        isRead: readFilter === 'all' ? undefined : readFilter === 'read',
        pageNumber: paginationModel.page + 1,
        pageSize: paginationModel.pageSize,
        sort: 'receivedAt:desc',
      });
      setMessages(response.data);
      setTotalCount(response.totalCount);
    } catch (error: any) {
      const msg = error?.response?.data?.message || 'Não foi possível carregar as mensagens recebidas.';
      setMessages([]);
      setTotalCount(0);
      setMessagesError(msg);
      setFeedback({ open: true, message: msg, severity: 'error' });
    } finally {
      setLoading(false);
    }
  }, [messageFilter, paginationModel.page, paginationModel.pageSize, statusFilter, readFilter]);

  useEffect(() => {
    loadUnreadCount();
    loadMessages();
  }, [loadUnreadCount, loadMessages]);

  const closeDialog = async () => {
    setDialogOpen(false);
    await loadUnreadCount();
  };

  const openDialog = async (msg: ContactMessage) => {
    setSelectedMessage(msg);
    setWhatsAppResponse('');
    setTabValue(0);
    setDialogOpen(true);
    if (!msg.isRead) {
      try {
        await apiService.markContactMessageAsRead(String(msg.id), true);
        setMessages((prev) => prev.map((m) => (m.id === msg.id ? { ...m, isRead: true } : m)));
        setUnreadCount((prev) => Math.max(0, prev - 1));
        window.dispatchEvent(new CustomEvent('unread-count-changed'));
      } catch (_) {}
    }
  };

  const updateField = (field: keyof ContactMessage, value: string | number) => {
    setSelectedMessage((prev) => (prev ? { ...prev, [field]: value } : prev));
  };

  const handleToggleRead = async (msg: ContactMessage) => {
    const newRead = !msg.isRead;
    try {
      await apiService.markContactMessageAsRead(String(msg.id), newRead);
      setMessages((prev) => prev.map((m) => (m.id === msg.id ? { ...m, isRead: newRead } : m)));
      setSelectedMessage((prev) => (prev && prev.id === msg.id ? { ...prev, isRead: newRead } : prev));
      setUnreadCount((prev) => (newRead ? Math.max(0, prev - 1) : prev + 1));
      window.dispatchEvent(new CustomEvent('unread-count-changed'));
    } catch (error: any) {
      setFeedback({
        open: true,
        message: error?.response?.data?.message || 'Não foi possível atualizar a mensagem.',
        severity: 'error',
      });
    }
  };

  const handleSaveMessage = async () => {
    if (!selectedMessage) return;
    try {
      await apiService.updateContactMessageStatus(String(selectedMessage.id), {
        status: selectedMessage.status,
        adminNotes: selectedMessage.adminNotes || undefined,
      });
      setFeedback({ open: true, message: 'Status da mensagem atualizado.', severity: 'success' });
      await closeDialog();
      await loadMessages();
    } catch (error: any) {
      setFeedback({
        open: true,
        message: error?.response?.data?.message || 'Não foi possível atualizar a mensagem.',
        severity: 'error',
      });
    }
  };

  const handleSendWhatsAppResponse = async () => {
    if (!selectedMessage) return;
    if (!whatsAppResponse.trim()) {
      setFeedback({ open: true, message: 'Informe a resposta para enviar por WhatsApp.', severity: 'error' });
      return;
    }

    setSendingWhatsApp(true);
    try {
      const response = await apiService.sendContactWhatsAppResponse(String(selectedMessage.id), whatsAppResponse.trim());
      setSelectedMessage(response.data);
      setMessages((prev) => prev.map((m) => (m.id === selectedMessage.id ? response.data : m)));
      setWhatsAppResponse('');
      setFeedback({ open: true, message: 'Resposta enviada por WhatsApp e mensagem marcada como resolvida.', severity: 'success' });
      await loadUnreadCount();
    } catch (error: any) {
      setFeedback({
        open: true,
        message: error?.response?.data?.message || 'Não foi possível enviar a resposta por WhatsApp.',
        severity: 'error',
      });
    } finally {
      setSendingWhatsApp(false);
    }
  };

  const columns: GridColDef[] = isXs
    ? [
        {
          field: 'isRead',
          headerName: '',
          width: 40,
          sortable: false,
          filterable: false,
          renderCell: (params) => (
            <Tooltip title={params.row.isRead ? 'Lida' : 'Não lida'}>
              {params.row.isRead
                ? <MarkReadIcon color="primary" fontSize="small" />
                : <MarkUnreadIcon color="error" fontSize="small" />}
            </Tooltip>
          ),
        },
        {
          field: 'name',
          headerName: 'Nome',
          flex: 1,
          minWidth: 100,
          renderCell: (params) => (
            <Typography variant="body2" sx={{ fontWeight: params.row.isRead ? 400 : 700, overflow: 'hidden', textOverflow: 'ellipsis' }}>
              {params.row.name}
            </Typography>
          ),
        },
        {
          field: 'subject',
          headerName: 'Assunto',
          flex: 1.2,
          minWidth: 110,
          renderCell: (params) => (
            <Typography variant="body2" sx={{ overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>
              {params.row.subject}
            </Typography>
          ),
        },
        {
          field: 'wantsWhatsAppResponse',
          headerName: 'WA',
          width: 48,
          sortable: false,
          filterable: false,
          renderCell: (params) => getWhatsAppSemaphore(params.row),
        },
        {
          field: 'receivedAt',
          headerName: 'Data',
          width: 80,
          valueFormatter: (value) => new Date(value).toLocaleDateString('pt-BR', { day: '2-digit', month: '2-digit' }),
        },
        {
          field: 'status',
          headerName: 'Status',
          width: 92,
          renderCell: (params) => (
            <Chip size="small" label={getStatusLabel(params.row.status)} color={getStatusColor(params.row.status)} />
          ),
        },
      ]
    : [
        {
          field: 'actions',
          type: 'actions',
          width: 56,
          getActions: (params) => [
            <GridActionsCellItem icon={<EditIcon />} label="Atender" onClick={() => openDialog(params.row)} />,
          ],
        },
        {
          field: 'name',
          headerName: 'Nome',
          flex: 1,
          minWidth: 180,
          renderCell: (params) => (
            <Box sx={{ display: 'flex', alignItems: 'center', gap: 1 }}>
              {!params.row.isRead && (
                <Box sx={{ width: 8, height: 8, borderRadius: '50%', bgcolor: 'primary.main', flexShrink: 0 }} />
              )}
              <Typography variant="body2" sx={{ fontWeight: params.row.isRead ? 400 : 700 }}>
                {params.row.name}
              </Typography>
            </Box>
          ),
        },
        {
          field: 'subject',
          headerName: 'Assunto',
          flex: 1,
          minWidth: 220,
          renderCell: (params) => (
            <Typography variant="body2" sx={{ fontWeight: params.row.isRead ? 400 : 600 }}>
              {params.row.subject}
            </Typography>
          ),
        },
        {
          field: 'wantsWhatsAppResponse',
          headerName: 'WhatsApp',
          width: 150,
          sortable: false,
          renderCell: (params) => getWhatsAppChip(params.row),
        },
        {
          field: 'receivedAt',
          headerName: 'Recebida em',
          width: 170,
          valueFormatter: (value) => new Date(value).toLocaleString('pt-BR'),
        },
        {
          field: 'status',
          headerName: 'Status',
          width: 150,
          renderCell: (params) => (
            <Chip size="small" label={getStatusLabel(params.row.status)} color={getStatusColor(params.row.status)} />
          ),
        },
      ];

  return (
    <Box sx={{ pb: { xs: 10, md: 0 } }}>
      <Stack direction={{ xs: 'column', md: 'row' }} justifyContent="space-between" alignItems={{ md: 'flex-start' }} spacing={2} sx={{ mb: 3 }}>
        <Box>
          <Stack direction="row" alignItems="center" spacing={1.5}>
            <Typography variant="h4" sx={{ fontWeight: 600 }}>
              Contato e Mensagens
            </Typography>
            {unreadCount > 0 && (
              <Chip
                label={`${unreadCount} não ${unreadCount === 1 ? 'lida' : 'lidas'}`}
                color="primary"
                size="small"
                sx={{ fontWeight: 700 }}
              />
            )}
          </Stack>
          <Typography color="text.secondary">
            Gerencie as mensagens recebidas pelo formulário de contato do site.
          </Typography>
        </Box>
      </Stack>

      <Paper sx={{ p: 2, mb: 2 }}>
        <Stack spacing={2}>
          <ToggleButtonGroup
            value={readFilter}
            exclusive
            onChange={(_e, val) => { if (val !== null) { setReadFilter(val); setPaginationModel((prev) => ({ ...prev, page: 0 })); } }}
            size="small"
          >
            <ToggleButton value="all">Todas</ToggleButton>
            <ToggleButton value="unread">
              <Badge badgeContent={unreadCount} color="primary" max={99}>
                <Box sx={{ pr: unreadCount > 0 ? 1 : 0 }}>Não lidas</Box>
              </Badge>
            </ToggleButton>
            <ToggleButton value="read">Lidas</ToggleButton>
          </ToggleButtonGroup>

          {isXs ? (
          <Stack spacing={1.5}>
            <TextField
              label="Buscar mensagem"
              value={messageFilter}
              onChange={(e) => setMessageFilter(e.target.value)}
              InputProps={{
                endAdornment: messageFilter ? (
                  <InputAdornment position="end">
                    <IconButton
                      aria-label="Limpar busca"
                      size="small"
                      onClick={() => {
                        setMessageFilter('');
                        setPaginationModel((prev) => ({ ...prev, page: 0 }));
                      }}
                      edge="end"
                    >
                      <CloseIcon fontSize="small" />
                    </IconButton>
                  </InputAdornment>
                ) : undefined,
              }}
              fullWidth
            />
            <Button
              variant="outlined"
              startIcon={<FilterListIcon />}
              onClick={() => setMobileFiltersOpen(true)}
              fullWidth
            >
              Filtrar
            </Button>
          </Stack>
        ) : (
          <Stack direction="row" spacing={2}>
            <TextField
              label="Buscar mensagem"
              value={messageFilter}
              onChange={(e) => setMessageFilter(e.target.value)}
              InputProps={{
                endAdornment: messageFilter ? (
                  <InputAdornment position="end">
                    <IconButton
                      aria-label="Limpar busca"
                      size="small"
                      onClick={() => {
                        setMessageFilter('');
                        setPaginationModel((prev) => ({ ...prev, page: 0 }));
                      }}
                      edge="end"
                    >
                      <CloseIcon fontSize="small" />
                    </IconButton>
                  </InputAdornment>
                ) : undefined,
              }}
              fullWidth
            />
            <FormControl sx={{ minWidth: 220 }}>
              <InputLabel>Status</InputLabel>
              <Select
                value={statusFilter}
                label="Status"
                onChange={(e) => setStatusFilter(e.target.value as 'all' | ContactMessageStatus)}
              >
                <MenuItem value="all">Todos</MenuItem>
                <MenuItem value={ContactMessageStatus.New}>Nova</MenuItem>
                <MenuItem value={ContactMessageStatus.InProgress}>Em atendimento</MenuItem>
                <MenuItem value={ContactMessageStatus.Resolved}>Resolvida</MenuItem>
                <MenuItem value={ContactMessageStatus.Archived}>Arquivada</MenuItem>
              </Select>
            </FormControl>
          </Stack>
        )}
        </Stack>
      </Paper>

      <Drawer
        anchor="bottom"
        open={mobileFiltersOpen}
        onClose={() => setMobileFiltersOpen(false)}
        PaperProps={{ sx: { p: 2, pb: 3, borderTopLeftRadius: 16, borderTopRightRadius: 16 } }}
      >
        <Stack spacing={2}>
          <Typography variant="h6" sx={{ fontWeight: 600 }}>
            Filtros
          </Typography>
          <FormControl fullWidth>
            <InputLabel>Status</InputLabel>
            <Select
              value={statusFilter}
              label="Status"
              onChange={(e) => setStatusFilter(e.target.value as 'all' | ContactMessageStatus)}
              sx={{ minHeight: 48 }}
            >
              <MenuItem value="all">Todos</MenuItem>
              <MenuItem value={ContactMessageStatus.New}>Nova</MenuItem>
              <MenuItem value={ContactMessageStatus.InProgress}>Em atendimento</MenuItem>
              <MenuItem value={ContactMessageStatus.Resolved}>Resolvida</MenuItem>
              <MenuItem value={ContactMessageStatus.Archived}>Arquivada</MenuItem>
            </Select>
          </FormControl>
          <Stack direction="row" spacing={1}>
            <Button
              variant="text"
              onClick={() => {
                setStatusFilter('all');
                setMobileFiltersOpen(false);
              }}
              fullWidth
            >
              Limpar
            </Button>
            <Button variant="contained" onClick={() => setMobileFiltersOpen(false)} fullWidth>
              Aplicar
            </Button>
          </Stack>
        </Stack>
      </Drawer>

      {messagesError && (
        <Alert severity="error" sx={{ mb: 2 }}>
          {messagesError}
        </Alert>
      )}

      {loading && !messages.length ? (
        <Box sx={{ display: 'flex', justifyContent: 'center', py: 8 }}>
          <CircularProgress />
        </Box>
      ) : (
        <Paper sx={{ p: 1 }}>
          <DataGrid
            autoHeight
            rows={messages}
            columns={columns}
            rowCount={totalCount}
            loading={loading}
            paginationMode="server"
            paginationModel={paginationModel}
            onPaginationModelChange={setPaginationModel}
            pageSizeOptions={[5, 10, 20]}
            disableRowSelectionOnClick
            onRowClick={isXs ? (params) => openDialog(params.row) : undefined}
            getRowHeight={isXs ? () => 'auto' : undefined}
            slots={{
              noRowsOverlay: () => (
                <Stack sx={{ height: 140 }} alignItems="center" justifyContent="center">
                  <Typography color="text.secondary">Nenhuma mensagem encontrada.</Typography>
                </Stack>
              ),
            }}
            sx={{
              border: 0,
              '& .MuiDataGrid-columnHeaders': {
                backgroundColor: 'action.hover',
              },
              '& .MuiDataGrid-cell .MuiIconButton-root': {
                width: 48,
                height: 48,
              },
            }}
          />
        </Paper>
      )}

      <Dialog open={dialogOpen} onClose={closeDialog} fullWidth maxWidth="md" fullScreen={isXs}>
        <DialogTitle>
          <Box sx={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
            <span>Atendimento da mensagem</span>
            {selectedMessage && (
              <Tooltip title={selectedMessage.isRead ? 'Marcar como não lida' : 'Marcar como lida'}>
                <IconButton
                  size="small"
                  onClick={() => handleToggleRead(selectedMessage)}
                  color={selectedMessage.isRead ? 'default' : 'primary'}
                >
                  {selectedMessage.isRead ? <MarkUnreadIcon /> : <MarkReadIcon />}
                </IconButton>
              </Tooltip>
            )}
          </Box>
        </DialogTitle>
        {selectedMessage && (
          <Tabs
            value={tabValue}
            onChange={(_, val) => setTabValue(val)}
            variant="fullWidth"
            sx={{ borderBottom: 1, borderColor: 'divider' }}
          >
            <Tab label="Mensagem & Atendimento" />
            <Tab
              label={
                <Box sx={{ display: 'flex', alignItems: 'center', gap: 1 }}>
                  <span>WhatsApp</span>
                  {getWhatsAppChip(selectedMessage)}
                </Box>
              }
            />
          </Tabs>
        )}
        <DialogContent sx={{ pb: isXs ? 12 : 2, pt: 2, height: { md: 620 } }}>
          {selectedMessage && (
            <Box>
              {tabValue === 0 && (
                <Stack spacing={2}>
                  <Stack direction={{ xs: 'column', md: 'row' }} spacing={2}>
                    <TextField label="Nome" value={selectedMessage.name} fullWidth InputProps={{ readOnly: true }} />
                  </Stack>
                  <Stack direction={{ xs: 'column', md: 'row' }} spacing={2}>
                    <TextField label="Telefone" value={selectedMessage.phone || ''} fullWidth InputProps={{ readOnly: true }} />
                    <TextField label="Assunto" value={selectedMessage.subject} fullWidth InputProps={{ readOnly: true }} />
                  </Stack>
                  <Stack direction="row" spacing={1} flexWrap="wrap">
                    <Chip
                      size="small"
                      color={selectedMessage.isRead ? 'default' : 'primary'}
                      label={selectedMessage.isRead ? 'Lida' : 'Não lida'}
                    />
                    <Chip
                      size="small"
                      color={selectedMessage.wantsWhatsAppResponse ? 'success' : 'default'}
                      label={selectedMessage.wantsWhatsAppResponse ? 'Aceita resposta por WhatsApp' : 'Não solicitou WhatsApp'}
                    />
                  </Stack>
                  <Alert severity={selectedMessage.isRead ? 'info' : 'warning'}>
                    {selectedMessage.isRead
                      ? 'Esta mensagem já foi marcada como lida.'
                      : 'Esta mensagem ainda está marcada como não lida.'}{' '}
                    <Button size="small" onClick={() => handleToggleRead(selectedMessage)} sx={{ ml: 1 }}>
                      {selectedMessage.isRead ? 'Marcar como não lida' : 'Marcar como lida'}
                    </Button>
                  </Alert>
                  <TextField label="Mensagem" value={selectedMessage.message} multiline minRows={5} fullWidth InputProps={{ readOnly: true }} />
                  <Stack direction={{ xs: 'column', md: 'row' }} spacing={2}>
                    <FormControl fullWidth>
                      <InputLabel>Status</InputLabel>
                      <Select
                        value={selectedMessage.status}
                        label="Status"
                        onChange={(e) => updateField('status', Number(e.target.value))}
                      >
                        <MenuItem value={ContactMessageStatus.New}>Nova</MenuItem>
                        <MenuItem value={ContactMessageStatus.InProgress}>Em atendimento</MenuItem>
                        <MenuItem value={ContactMessageStatus.Resolved}>Resolvida</MenuItem>
                        <MenuItem value={ContactMessageStatus.Archived}>Arquivada</MenuItem>
                      </Select>
                    </FormControl>
                    <TextField
                      label="Recebida em"
                      value={new Date(selectedMessage.receivedAt).toLocaleString('pt-BR')}
                      fullWidth
                      InputProps={{ readOnly: true }}
                    />
                  </Stack>
                  <TextField
                    label="Notas administrativas"
                    value={selectedMessage.adminNotes || ''}
                    onChange={(e) => updateField('adminNotes', e.target.value)}
                    multiline
                    minRows={4}
                    fullWidth
                  />
                </Stack>
              )}

              {tabValue === 1 && (
                <Stack spacing={2}>
                  <Stack direction="row" spacing={1} alignItems="center" flexWrap="wrap">
                    <WhatsAppIcon color={selectedMessage.wantsWhatsAppResponse ? 'success' : 'disabled'} />
                    <Typography variant="subtitle1" sx={{ fontWeight: 700 }}>
                      Conversa de WhatsApp
                    </Typography>
                  </Stack>

                  {!selectedMessage.wantsWhatsAppResponse ? (
                    <Alert severity="info">
                      O visitante não marcou a opção para receber resposta por WhatsApp no formulário público.
                    </Alert>
                  ) : !selectedMessage.phone ? (
                    <Alert severity="warning">
                      O visitante autorizou WhatsApp, mas a mensagem não possui telefone salvo. Não é possível enviar resposta por WhatsApp.
                    </Alert>
                  ) : (
                    <>
                      {selectedMessage.whatsAppMessages && selectedMessage.whatsAppMessages.length > 0 ? (
                        <Box sx={{
                          maxHeight: 250,
                          overflowY: 'auto',
                          p: 1.5,
                          borderRadius: 1,
                          bgcolor: 'grey.50',
                          border: '1px solid',
                          borderColor: 'grey.200',
                          display: 'flex',
                          flexDirection: 'column',
                          gap: 1
                        }}>
                          {selectedMessage.whatsAppMessages.map((msg) => (
                            <Box
                              key={msg.id}
                              sx={{
                                maxWidth: '90%',
                                alignSelf: msg.isFromMe ? 'flex-end' : 'flex-start',
                                bgcolor: msg.isFromMe ? 'success.light' : 'grey.300',
                                color: msg.isFromMe ? 'success.contrastText' : 'text.primary',
                                p: 1,
                                px: 1.5,
                                borderRadius: msg.isFromMe
                                  ? '8px 8px 0px 8px'
                                  : '8px 8px 8px 0px',
                                boxShadow: 1,
                                display: 'flex',
                                alignItems: 'center',
                                gap: 2,
                              }}
                            >
                              <Typography variant="body2" sx={{ wordBreak: 'break-word', flexGrow: 1 }}>
                                {msg.body}
                              </Typography>
                              <Typography
                                variant="caption"
                                sx={{
                                  whiteSpace: 'nowrap',
                                  fontSize: '0.65rem',
                                  opacity: 0.8,
                                  ml: 'auto',
                                  alignSelf: 'center',
                                }}
                              >
                                {new Date(msg.sentAt).toLocaleString('pt-BR', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' })}
                              </Typography>
                              {msg.isFromMe && msg.deliveryStatus && DELIVERY_LABELS[msg.deliveryStatus] && (
                                <Tooltip title={msg.deliveryStatus === 'Failed' ? (msg.deliveryError || 'Falha na entrega') : ''}>
                                  <Chip
                                    size="small"
                                    color={DELIVERY_LABELS[msg.deliveryStatus].color}
                                    label={DELIVERY_LABELS[msg.deliveryStatus].label}
                                    sx={{ height: 20, fontSize: '0.65rem' }}
                                  />
                                </Tooltip>
                              )}
                            </Box>
                          ))}
                        </Box>
                      ) : selectedMessage.whatsAppResponseText ? (
                        <Alert severity="success">
                          Última resposta enviada em {selectedMessage.whatsAppResponseSentAt ? new Date(selectedMessage.whatsAppResponseSentAt).toLocaleString('pt-BR') : 'data não registrada'}: {selectedMessage.whatsAppResponseText}
                        </Alert>
                      ) : (
                        <Typography variant="body2" color="text.secondary" sx={{ py: 2, textAlign: 'center' }}>
                          Nenhuma mensagem no histórico do WhatsApp.
                        </Typography>
                      )}

                      <TextField
                        label="Mensagem de resposta"
                        value={whatsAppResponse}
                        onChange={(e) => setWhatsAppResponse(e.target.value.slice(0, getMaxResponseLength(selectedMessage)))}
                        multiline
                        minRows={3}
                        fullWidth
                        disabled={sendingWhatsApp}
                        inputProps={{ maxLength: getMaxResponseLength(selectedMessage) }}
                        error={whatsAppResponse.length >= getMaxResponseLength(selectedMessage)}
                        helperText={
                          <Box component="span" sx={{ display: 'flex', justifyContent: 'space-between', gap: 2 }}>
                            <span>
                              {isWhatsAppWindowOpen(selectedMessage)
                                ? 'Ao enviar, a mensagem será marcada como resolvida e lida.'
                                : 'Será enviada como modelo da Casa, em um único parágrafo (quebras de linha são removidas). Ao enviar, a mensagem será marcada como resolvida e lida.'}
                            </span>
                            <span>{whatsAppResponse.length}/{getMaxResponseLength(selectedMessage)}</span>
                          </Box>
                        }
                      />
                      {getReplyTemplate(selectedMessage) && (
                        <Box>
                          <Typography variant="caption" color="text.secondary">
                            Como o visitante vai receber no WhatsApp
                          </Typography>
                          <Box
                            sx={{
                              mt: 0.5,
                              p: 1.5,
                              maxWidth: 420,
                              borderRadius: 2,
                              bgcolor: '#d9fdd3',
                              color: '#111b21',
                              whiteSpace: 'pre-wrap',
                              wordBreak: 'break-word',
                              typography: 'body2',
                            }}
                          >
                            {getReplyTemplate(selectedMessage)?.before}
                            <Box component="span" sx={{ fontWeight: 700, opacity: whatsAppResponse.trim() ? 1 : 0.45 }}>
                              {flattenTemplateText(whatsAppResponse) || '(sua resposta aparece aqui)'}
                            </Box>
                            {getReplyTemplate(selectedMessage)?.after}
                          </Box>
                        </Box>
                      )}
                      <Button
                        variant="contained"
                        color="success"
                        startIcon={sendingWhatsApp ? <CircularProgress size={18} color="inherit" /> : <WhatsAppIcon />}
                        onClick={handleSendWhatsAppResponse}
                        disabled={sendingWhatsApp || !whatsAppResponse.trim() || whatsAppResponse.length > getMaxResponseLength(selectedMessage)}
                        sx={{ alignSelf: { xs: 'stretch', md: 'flex-start' } }}
                      >
                        Enviar resposta por WhatsApp
                      </Button>
                    </>
                  )}
                </Stack>
              )}
            </Box>
          )}
        </DialogContent>
        {isXs ? (
          <Box
            sx={{
              position: 'fixed',
              bottom: 0,
              left: 0,
              right: 0,
              p: 2,
              bgcolor: 'background.paper',
              borderTop: '1px solid',
              borderColor: 'divider',
            }}
          >
            <Stack direction="row" spacing={1}>
              <Button onClick={closeDialog} fullWidth>
                Cancelar
              </Button>
              <Button variant="contained" onClick={handleSaveMessage} fullWidth>
                Salvar
              </Button>
            </Stack>
          </Box>
        ) : (
          <DialogActions>
            <Button onClick={closeDialog}>Cancelar</Button>
            <Button variant="contained" onClick={handleSaveMessage}>
              Salvar atendimento
            </Button>
          </DialogActions>
        )}
      </Dialog>

      <Snackbar
        open={feedback.open}
        autoHideDuration={4000}
        onClose={() => setFeedback((prev) => ({ ...prev, open: false }))}
        anchorOrigin={{ vertical: dialogOpen ? 'top' : 'bottom', horizontal: 'center' }}
      >
        <Alert
          severity={feedback.severity}
          variant="filled"
          onClose={() => setFeedback((prev) => ({ ...prev, open: false }))}
        >
          {feedback.message}
        </Alert>
      </Snackbar>
    </Box>
  );
};

export default ContactMessagesPage;
