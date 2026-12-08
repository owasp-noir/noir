FROM mcr.microsoft.com/dotnet/sdk:8.0.408 AS build
WORKDIR /app
COPY src .
RUN dotnet publish -c Release -o /publish

FROM mcr.microsoft.com/dotnet/aspnet:8.0.15
COPY --from=build /publish /app
ENTRYPOINT ["dotnet", "/app/Catalog.dll"]
